import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared

/// Any-thread Codex hook strict-mode reader backed by `GlobalSettingsStore.sharedSessionSettings()`.
private struct SharedSessionCodexHookApprovalSettings: CodexHookApprovalSettingsProviding {
    func codexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        GlobalSettingsStore.sharedSessionSettings().codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }
}

/// The executable composition owns the live scope and provider coordinators. Presentation
/// consumes these same objects; it cannot create a second writer or provider lifecycle.
@AgentSessionActor
final class AgentSessionRuntimeHost {
    enum RunRoutingCleanup: ClaudeControllerRoutingCleanupToken {
        case registered([MCPRunRoutingCleanupReceipt])
    }

    typealias RunRoutingCleaner = @AgentSessionActor (_ cleanup: RunRoutingCleanup, _ routeID: Int, _ reason: String) async -> Void
    typealias RunToolCanceller = @AgentSessionActor (_ runID: UUID, _ reason: String?) -> Int
    typealias CodexAgentRunWaitDrain = @AgentSessionActor (
        _ runID: UUID, _ runAttemptID: UUID?, _ source: String, _ steeringMessage: String?
    ) async -> Bool
    nonisolated static let childAgentRunWaitDrainTimeoutSeconds: TimeInterval = 2.0

    let route: MCPHostRouteResources
    private let releaseExecutionRoute: (@AgentSessionActor () async -> Void)?
    #if DEBUG
        private let usesInjectedTestRouting: Bool
        var test_beforeReleasingResources: (@AgentSessionActor () async -> Void)?
    #endif
    var routeID: Int {
        route.identity.routeID
    }

    /// Whether this host owns a canonical independent workspace route (leased in production, or
    /// bound to a canonical workspace activation in isolated host tests) rather than a DEBUG
    /// bootstrap window route.
    var isCanonicalIndependentHost: Bool {
        #if DEBUG
            route.isLeaseManaged || workspaceActivation != nil
        #else
            true
        #endif
    }

    let runRoutingCleaner: RunRoutingCleaner
    let runToolCanceller: RunToolCanceller
    let scope: AgentSessionRuntimeStore.Scope
    nonisolated let w25SnapshotCache = OSAllocatedUnfairLock(uncheckedState: W25HostSnapshotCache())
    private var didCompleteBootstrapSetup = false
    private let pendingActiveAgentRunWaitDrain: CodexAgentRunWaitDrain?
    let codexCoordinator: CodexAgentModeCoordinator
    let claudeCoordinator: ClaudeAgentModeCoordinator
    let providerBindingService: AgentModeProviderBindingService
    private var providerPermissionObservation: AnyCancellable?
    private var computerUseObservation: AnyCancellable?
    let providerResources: AgentRunProviderComposition
    let modelRouterSettingsStore: GlobalSettingsStore
    let claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
    private(set) lazy var workspaceSwitchCleanup = AgentModeWorkspaceSwitchCleanupProvider(
        codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator
    )
    private(set) var workspaceActivation: AgentSessionHostWorkspaceActivation?
    /// When a window last stopped presenting this host. Orders background projects; never saved.
    var lastPresentedAt: Date? {
        didSet {
            if lastPresentedAt != oldValue {
                scope.noteBackgroundProjectHostChanged()
            }
        }
    }

    private(set) var retainedControlRegistration: AgentRunSessionStore.Registration?

    func retainControlRegistration(
        _ registration: AgentRunSessionStore.Registration,
        onReleased: @escaping @AgentSessionActor @Sendable () -> Void
    ) {
        guard workspaceActivation?.retainedCarrierSessionID == registration.sessionID,
              retainedControlRegistration != registration else { return }
        retainedControlRegistration = registration
        let release: @AgentSessionActor @Sendable (AgentRunSessionStore.Registration) -> Void = { [weak self] registration in
            guard let self, retainedControlRegistration == registration else { return }
            retainedControlRegistration = nil
            scope.presentation.notifyTranscriptReaders()
            onReleased()
        }
        let store = route.agentRunSessionStore
        Task {
            let observing = await store.observeRegistrationEnd(registration) { registration in
                await release(registration)
            }
            if !observing { release(registration) }
        }
    }

    private(set) lazy var originatingContextSource: MCPHostRouteResources.ProviderContextSource = { [weak self] runID, tabID in
        self?.captureProviderContext(runID: runID, tabID: tabID)
    }

    /// Install immutable activation/resource ownership before making any visible session. A
    /// later activation must compose another host; it cannot retarget this host's old requests.
    func installWorkspaceActivation(
        _ activation: AgentSessionHostWorkspaceActivation,
        attachmentWorkspaceDirectory: URL, suppressesAttachmentPersistence: Bool
    ) async throws {
        guard workspaceActivation == nil, scope.sessions.isEmpty, scope.attachments.configuration == nil,
              activation.isPresenterCurrent, activation.authority.windowID == routeID, !route.isClosing,
              let workspaceID = activation.key.owner.workspaceID
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let storage = AgentSessionPersistenceRuntime.CanonicalStorage(workspaceID: workspaceID) { id in
            guard let snapshot = await activation.authority.canonicalWorkspaceSnapshot(id), snapshot.health != .removed,
                  let workspace = try? WorkspaceModel.sessionWorkspace(from: snapshot.document),
                  workspace.id == id else { return nil }
            return workspace
        }
        let attachments = try await AgentSessionStorageInputs.canonicalAttachmentConfiguration(
            storage: storage, workspaceDirectory: attachmentWorkspaceDirectory,
            isSuppressed: suppressesAttachmentPersistence,
            resourcesAreCurrent: { [route] in activation.isCurrent && !route.isClosing }
        )
        try Task.checkCancellation()
        guard workspaceActivation == nil, scope.sessions.isEmpty, scope.attachments.configuration == nil,
              activation.isPresenterCurrent, !route.isClosing
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        workspaceActivation = activation
        do {
            try activation.bind(to: self)
        } catch {
            workspaceActivation = nil
            throw error
        }
        scope.attachments.configuration = attachments
        if route.identity.kind == .independent {
            codexCoordinator.installOriginatingContextSource(originatingContextSource)
        }
        installCanonicalContinuationLauncher()
    }

    func captureStartupResources(
        for command: AgentSessionRuntimeStore.Command
    ) async throws -> AgentSessionHostStartupResources {
        try command.requireCurrent()
        guard command.writer.scope === scope, let activation = workspaceActivation,
              activation.isCurrent, !route.isClosing
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let captured = try await activation.capture(command: command, route: route)
        try Task.checkCancellation()
        try command.requireCurrent()
        guard activation.isCurrent, !route.isClosing else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return captured
    }

    /// Lifetime policy stays with the caller. This composes explicit resource release onto the
    /// existing exact drain, never onto presentation detach or Stop.
    func beginRetirement(adapters: AgentSessionHostDrainRuntime.Adapters) -> AgentSessionHostDrainRuntime {
        AgentSessionHostDrainRuntime.begin(scope: scope, owner: self, adapters: adapters, releaseResources: { [self] in
            await releaseOwnedResources()
        })
    }

    /// Only for a factory candidate that has never been published or admitted. Once the link
    /// runtime exists, join its real effect producers even if the candidate has no sessions.
    func discardUnpublishedVisibleCandidate() async {
        precondition(scope.sessions.isEmpty && scope.retainedDrain == nil)
        precondition(!AgentSessionRuntimeStore.shared.retainedExecutionHosts.contains { $0 === self })
        if scope.linkExecution != nil {
            beginRetirement().startIfNeeded()
            return
        }
        scope.beginRetirement()
        guard scope.releaseUnpublishedWriterClaims() else {
            preconditionFailure("An unpublished candidate cannot own admitted effects")
        }
        await releaseOwnedResources()
    }

    private func releaseOwnedResources() async {
        #if DEBUG
            await test_beforeReleasingResources?()
        #endif
        if let releaseExecutionRoute {
            await workspaceActivation?.release()
            await releaseExecutionRoute()
        } else {
            await route.close()
            await workspaceActivation?.release()
        }
        scope.noteBackgroundProjectHostChanged()
    }

    /// The legacy launch projection is shared by the app composition root and injected fixtures.
    /// Canonical request-local launch inputs replace its fallback at executable-host activation.
    nonisolated static func makeSessionWorkspaceProviders(
        fallbackWorkspacePath: @escaping @AgentSessionActor () -> String?
    ) -> (
        sessionWorkspacePath: @AgentSessionActor (AgentTabSession) throws -> String?,
        codexRuntimeWorkspacePaths: @AgentSessionActor (AgentTabSession) throws -> CodexRuntimeWorkspacePaths
    ) {
        (
            sessionWorkspacePath: { session in
                try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(
                    bindings: session.worktreeBindings, fallbackWorkspacePath: fallbackWorkspacePath()
                )
            },
            codexRuntimeWorkspacePaths: { session in
                try AgentWorktreeRuntimeWorkspaceResolver.codexRuntimeWorkspacePaths(
                    bindings: session.worktreeBindings, fallbackWorkspacePath: fallbackWorkspacePath()
                )
            }
        )
    }

    nonisolated static func defaultConnectionPolicyInstaller(
        clientName: String, windowID: Int, restrictedTools: Set<String>, oneShot: Bool,
        reason: String?, ttl: TimeInterval, tabID: UUID?, runID: UUID?, additionalTools: Set<String>?,
        purpose: MCPRunPurpose, taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        allowsAgentExternalControlTools: Bool = false, requiresExpectedAgentPID: Bool = false
    ) async {
        await ServerNetworkManager.shared.installClientConnectionPolicy(
            for: clientName, windowID: windowID, restrictedTools: restrictedTools, oneShot: oneShot,
            reason: reason, ttl: ttl, tabID: tabID, runID: runID, additionalTools: additionalTools,
            purpose: purpose, taskLabelKind: taskLabelKind,
            allowsAgentExternalControlTools: allowsAgentExternalControlTools,
            requiresExpectedAgentPID: requiresExpectedAgentPID
        )
    }

    init(
        route: MCPHostRouteResources,
        executionRouteLease: MCPHostRouteResources.LeaseOwner.Lease? = nil,
        workspacePath: @escaping @AgentSessionActor (AgentTabSession) throws -> String?,
        runtimeWorkspacePaths: @escaping @AgentSessionActor (AgentTabSession) throws -> CodexRuntimeWorkspacePaths,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        modelRouterSettingsStore: GlobalSettingsStore,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink,
        perfRecorder: any AgentModePerfRecording, providerResources: AgentRunProviderComposition? = nil,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
    ) {
        precondition(route.isLeaseManaged == (executionRouteLease != nil), "A leased route requires an execution lease")
        let releaseExecutionRoute = executionRouteLease?.transferToExecutionHost(on: route)
        precondition(executionRouteLease == nil || releaseExecutionRoute != nil, "Transfer the execution lease synchronously at acquisition")
        scope = AgentSessionRuntimeStore.shared.makeScope()
        self.route = route
        self.releaseExecutionRoute = releaseExecutionRoute
        #if DEBUG
            usesInjectedTestRouting = false
        #endif
        self.modelRouterSettingsStore = modelRouterSettingsStore
        self.claudeControllerFactory = claudeControllerFactory
        pendingActiveAgentRunWaitDrain = nil
        let routeID = route.identity.routeID
        let tools = route.toolExecutionRuntime
        runRoutingCleaner = Self.cleanRunRouting
        runToolCanceller = { tools.cancelActiveToolsForRun(runID: $0, reason: $1) }
        let providerBindingService = AgentModeProviderBindingService()
        self.providerBindingService = providerBindingService
        self.providerResources = providerResources ?? .live()
        codexCoordinator = CodexAgentModeCoordinator(
            windowID: routeID,
            routingOwner: route.identity.kind == .independent ? route : nil,
            runtimeWorkspacePathsProvider: runtimeWorkspacePaths,
            codexControllerFactory: { runID, tabID, routeID, workspacePaths, permissionProfile, _, computerUseEnabled, capabilities, contextWindowSelection in
                let client = CodexAppServerClient(provisionsRepoPromptMCPOnStart: false)
                let sessionSettings = GlobalSettingsStore.sharedSessionSettings()
                let options = CodexNativeSessionController.Options.agentModeDefault(
                    approvalPolicyProvider: { permissionProfile.codexApprovalPolicy },
                    sandboxModeProvider: { permissionProfile.codexSandboxMode },
                    approvalReviewerProvider: { permissionProfile.codexApprovalReviewer },
                    shellToolEnabled: permissionProfile == .mcpSafeDefaults ? true : nil,
                    suppressThirdPartyMCPServers: permissionProfile.codexSuppressesThirdPartyMCPServers,
                    capabilities: capabilities,
                    goalSupportEnabled: CodexGoalSupport.isEnabled(persistedValue: sessionSettings.codexGoalSupportEnabledStored),
                    reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled(persistedValue: sessionSettings.codexReasoningSummariesEnabledStored),
                    memoriesEnabled: CodexMemories.isEnabled(persistedValue: sessionSettings.codexMemoriesEnabledStored),
                    computerUseEnabled: computerUseEnabled,
                    contextWindowSelection: contextWindowSelection,
                    readsUserConfiguredRequestPermissions: permissionProfile == .userConfigured
                )
                return CodexNativeSessionController(
                    client: client,
                    runID: runID,
                    tabID: tabID,
                    windowID: routeID,
                    workspacePaths: workspacePaths,
                    options: options,
                    clientShutdownBehavior: .stopOnShutdown,
                    expectedMCPClientName: AgentProviderKind.codexExec.mcpClientNameHint,
                    perfRecorder: perfRecorder
                )
            },
            connectionPolicyInstaller: connectionPolicyInstaller,
            shouldManageCodexTooling: true,
            codexCapabilitiesForLaunch: { isMCPRelated in
                providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: isMCPRelated)
            },
            codexHookApprovalSettings: SharedSessionCodexHookApprovalSettings(),
            activeToolQuery: { runID in tools.hasActiveToolExecutions(runID: runID) },
            activeAgentRunWaitQuery: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) },
            stallWatchdogProbeThreshold: 90,
            stallWatchdogRecoveryThreshold: 300,
            catalogDiagnosticsSink: catalogDiagnosticsSink,
            perfRecorder: perfRecorder,
            initialLastUsedReasoningEffort: CodexAgentToolPreferences.lastUsedReasoningEffort(),
            initialLastUsedReasoningEffortsByModelSlug: CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug()
        )
        claudeCoordinator = ClaudeAgentModeCoordinator(
            windowID: routeID,
            workspacePathProvider: workspacePath,
            claudeControllerFactory: claudeControllerFactory,
            awaitNoActiveMCPTools: { runID in try await tools.awaitNoActiveToolExecutions(runID: runID) },
            toolEndedCount: { runID in tools.toolEndedCount(runID: runID) },
            hasActiveMCPTools: { runID in tools.hasActiveToolExecutions(runID: runID) },
            hasActiveChildAgentRunWaits: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) }
        )
        scope.installExecutableHost(self)
        scope.onSessionsDidChange = { [weak self] changedTabIDs in
            self?.w25_refreshSnapshotCaches(for: changedTabIDs)
        }
        scope.handoff.onProviderSwitchMutationChanged = { [weak self] mutation in
            self?.w25SnapshotCache.withLock { $0.providerSwitchMutation = mutation }
        }
        codexCoordinator.setActiveAgentRunWaitDrain(makeChildAgentRunWaitDrain())
        observeProviderPermissionPreferences()
        didCompleteBootstrapSetup = true
        let routeToolSupport = effectiveWorkflowRouteToolSupport
        let drafts = scope.drafts
        let currentSwitchMutation = scope.handoff.providerSwitchMutation
        w25SnapshotCache.withLock {
            $0.effectiveWorkflowRouteToolSupport = routeToolSupport
            $0.drafts = drafts
            $0.providerSwitchMutation = currentSwitchMutation
        }
    }

    nonisolated func w25_cachedProviderSwitchMutation() -> AgentSessionHandoffRuntime.ProviderSwitchMutation? {
        w25SnapshotCache.withLock(\.providerSwitchMutation)
    }

    /// Synchronous bootstrap constructor callable from `@MainActor` during window construction.
    /// Registers the deferred scope and attaches host hooks asynchronously on `@AgentSessionActor`.
    nonisolated init(
        bootstrapRoute route: MCPHostRouteResources,
        workspacePath: @escaping @AgentSessionActor (AgentTabSession) throws -> String?,
        runtimeWorkspacePaths: @escaping @AgentSessionActor (AgentTabSession) throws -> CodexRuntimeWorkspacePaths,
        connectionPolicyInstaller: @escaping AgentRunExecutionContracts.ConnectionPolicyInstaller,
        modelRouterSettingsStore: GlobalSettingsStore,
        catalogDiagnosticsSink: any AgentSessionLinkCatalogEventSink,
        perfRecorder: any AgentModePerfRecording,
        providerResources: AgentRunProviderComposition? = nil,
        claudeControllerFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
    ) {
        precondition(!route.isLeaseManaged, "Leased routes must use the @AgentSessionActor initializer")
        scope = AgentSessionRuntimeStore.shared.makeDeferredScope()
        self.route = route
        releaseExecutionRoute = nil
        #if DEBUG
            usesInjectedTestRouting = false
        #endif
        self.modelRouterSettingsStore = modelRouterSettingsStore
        self.claudeControllerFactory = claudeControllerFactory
        pendingActiveAgentRunWaitDrain = nil
        let routeID = route.identity.routeID
        let tools = route.toolExecutionRuntime
        runRoutingCleaner = Self.cleanRunRouting
        runToolCanceller = { tools.cancelActiveToolsForRun(runID: $0, reason: $1) }
        let providerBindingService = AgentModeProviderBindingService()
        self.providerBindingService = providerBindingService
        self.providerResources = providerResources ?? .live()
        codexCoordinator = CodexAgentModeCoordinator(
            windowID: routeID,
            routingOwner: route.identity.kind == .independent ? route : nil,
            runtimeWorkspacePathsProvider: runtimeWorkspacePaths,
            codexControllerFactory: { runID, tabID, routeID, workspacePaths, permissionProfile, _, computerUseEnabled, capabilities, contextWindowSelection in
                let client = CodexAppServerClient(provisionsRepoPromptMCPOnStart: false)
                let sessionSettings = GlobalSettingsStore.sharedSessionSettings()
                let options = CodexNativeSessionController.Options.agentModeDefault(
                    approvalPolicyProvider: { permissionProfile.codexApprovalPolicy },
                    sandboxModeProvider: { permissionProfile.codexSandboxMode },
                    approvalReviewerProvider: { permissionProfile.codexApprovalReviewer },
                    shellToolEnabled: permissionProfile == .mcpSafeDefaults ? true : nil,
                    suppressThirdPartyMCPServers: permissionProfile.codexSuppressesThirdPartyMCPServers,
                    capabilities: capabilities,
                    goalSupportEnabled: CodexGoalSupport.isEnabled(persistedValue: sessionSettings.codexGoalSupportEnabledStored),
                    reasoningSummariesEnabled: CodexReasoningSummaries.isEnabled(persistedValue: sessionSettings.codexReasoningSummariesEnabledStored),
                    memoriesEnabled: CodexMemories.isEnabled(persistedValue: sessionSettings.codexMemoriesEnabledStored),
                    computerUseEnabled: computerUseEnabled,
                    contextWindowSelection: contextWindowSelection,
                    readsUserConfiguredRequestPermissions: permissionProfile == .userConfigured
                )
                return CodexNativeSessionController(
                    client: client,
                    runID: runID,
                    tabID: tabID,
                    windowID: routeID,
                    workspacePaths: workspacePaths,
                    options: options,
                    clientShutdownBehavior: .stopOnShutdown,
                    expectedMCPClientName: AgentProviderKind.codexExec.mcpClientNameHint,
                    perfRecorder: perfRecorder
                )
            },
            connectionPolicyInstaller: connectionPolicyInstaller,
            shouldManageCodexTooling: true,
            codexCapabilitiesForLaunch: { isMCPRelated in
                providerBindingService.codexCapabilitiesForLaunch(isMCPRelated: isMCPRelated)
            },
            codexHookApprovalSettings: SharedSessionCodexHookApprovalSettings(),
            activeToolQuery: { runID in tools.hasActiveToolExecutions(runID: runID) },
            activeAgentRunWaitQuery: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) },
            stallWatchdogProbeThreshold: 90,
            stallWatchdogRecoveryThreshold: 300,
            catalogDiagnosticsSink: catalogDiagnosticsSink,
            perfRecorder: perfRecorder,
            initialLastUsedReasoningEffort: CodexAgentToolPreferences.lastUsedReasoningEffort(),
            initialLastUsedReasoningEffortsByModelSlug: CodexAgentToolPreferences.lastUsedReasoningEffortsByModelSlug()
        )
        claudeCoordinator = ClaudeAgentModeCoordinator(
            windowID: routeID,
            workspacePathProvider: workspacePath,
            claudeControllerFactory: claudeControllerFactory,
            awaitNoActiveMCPTools: { runID in try await tools.awaitNoActiveToolExecutions(runID: runID) },
            toolEndedCount: { runID in tools.toolEndedCount(runID: runID) },
            hasActiveMCPTools: { runID in tools.hasActiveToolExecutions(runID: runID) },
            hasActiveChildAgentRunWaits: { runID in tools.hasActiveChildAgentRunWaits(runID: runID) }
        )
        Task { @AgentSessionActor [weak self] in
            self?.finishBootstrapSetupIfNeeded()
        }
    }

    func finishBootstrapSetupIfNeeded(activeAgentRunWaitDrain: CodexAgentRunWaitDrain? = nil) {
        guard !didCompleteBootstrapSetup else { return }
        didCompleteBootstrapSetup = true
        AgentSessionRuntimeStore.shared.attachDeferredScope(scope)
        scope.installExecutableHost(self)
        scope.onSessionsDidChange = { [weak self] changedTabIDs in
            self?.w25_refreshSnapshotCaches(for: changedTabIDs)
        }
        scope.handoff.onProviderSwitchMutationChanged = { [weak self] mutation in
            self?.w25SnapshotCache.withLock { $0.providerSwitchMutation = mutation }
        }
        codexCoordinator.setActiveAgentRunWaitDrain(activeAgentRunWaitDrain ?? pendingActiveAgentRunWaitDrain ?? makeChildAgentRunWaitDrain())
        observeProviderPermissionPreferences()
        let routeToolSupport = effectiveWorkflowRouteToolSupport
        let drafts = scope.drafts
        let currentSwitchMutation = scope.handoff.providerSwitchMutation
        w25SnapshotCache.withLock {
            $0.effectiveWorkflowRouteToolSupport = routeToolSupport
            $0.drafts = drafts
            $0.providerSwitchMutation = currentSwitchMutation
        }
    }

    /// Retain the execution owner, not its presenter. A missing presentation is neither a
    /// drained child wait nor authority to attribute steering to a replacement run attempt.
    func makeChildAgentRunWaitDrain(timeoutSeconds: TimeInterval = childAgentRunWaitDrainTimeoutSeconds) -> CodexAgentRunWaitDrain {
        { [weak scope, tools = route.toolExecutionRuntime] runID, runAttemptID, source, steeringMessage in
            // A coordinator belongs to scope.execution. Retain scope only while this drain
            // actually runs, rather than forming an installed coordinator/execution cycle.
            let scope = scope
            return await tools.wakeAndDrainAgentRunWaitersOwnedByActiveRun(
                runID: runID, source: source, steeringMessage: steeringMessage,
                timeoutSeconds: timeoutSeconds,
                steeringOriginRunID: {
                    guard scope?.sessions.values.contains(where: {
                        $0.runID == runID && $0.activeRunAttemptID == runAttemptID && $0.runState.isActive
                    }) == true else { return nil }
                    return runID
                },
                publicationForSessionID: { scope?.mcp.waitPublication(sessionID: $0) }
            )
        }
    }

    func makeClaudeCapabilities(
        links: AgentSessionLinkExecutionRuntime,
        inputEnvironmentForSession: @escaping @AgentSessionActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        sessionTitle: @escaping @AgentSessionActor (AgentTabSession) -> String
    ) -> ClaudeAgentModeCoordinator.HostCapabilities {
        let inputEnvironmentForSession = workspaceActivation == nil ? inputEnvironmentForSession : makeCanonicalInputEnvironment()
        let persistence = scope.persistence
        let handoff = scope.handoff
        var capabilities = ClaudeAgentModeCoordinator.HostCapabilities(
            isSessionCurrent: { [weak scope] session in scope?.sessions[session.tabID] === session },
            requestUIRefresh: { [weak scope] session, urgent in
                guard let scope, scope.sessions[session.tabID] === session else { return }
                session.noteMonitorObservationInputsChanged()
                scope.mcp.handleObservedMCPStateChange(for: session)
                scope.presentation.makeRunHooks().requestUIRefresh(session, urgent)
            },
            scheduleSave: { persistence.scheduleSave(for: $0) },
            stageClaudeResumeRecoveryHandoff: { session in
                await links.prepareResumeRecoveryHandoff(
                    for: session, sourceTitle: sessionTitle(session), environment: inputEnvironmentForSession(session)
                ).permitsFreshSession
            },
            prependPendingHandoff: { handoff.prependPendingHandoffIfNeeded($0, session: $1) },
            qualifyAgentSessionLinkProviderInputRoute: { session, routeWait in
                await links.qualifyProviderInputRoute(for: session, routeWait: routeWait)
            },
            hasCurrentAgentSessionLinkProviderInputRoute: { session, qualification in
                links.agentSessionLinkHasCurrentProviderInputRoute(for: session, qualification: qualification)
            },
            decorateAgentSessionLinkPrompt: { text, session, dispatchID in
                links.agentSessionLinkDecoratedProviderText(text, session: session, dispatchID: dispatchID)
            },
            acquireAgentSessionLinkPhysicalDispatch: { session, dispatchID in
                links.agentSessionLinkAcquirePhysicalDispatch(for: session, dispatchID: dispatchID)
            },
            recordAgentSessionLinkPhysicalDispatchNotAttempted: { session, dispatchID in
                links.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: dispatchID)
            },
            recordAgentSessionLinkPhysicalDispatchFailure: { session, dispatchID in
                links.agentSessionLinkRecordPhysicalDispatchFailure(for: session, dispatchID: dispatchID)
            },
            proveLocalInput: { session, claim in
                await links.agentSessionLinkProveProviderInput(for: session, claim: claim)
            },
            handoffLocalInput: { session, dispatchID, claim, proof in
                links.agentSessionLinkHandoffProviderInput(for: session, dispatchID: dispatchID, claim: claim, proof: proof)
            },
            acceptAgentSessionLinkPromptClaim: { session, context, claim in
                links.acceptAgentSessionLinkDispatch(session: session, context: context, claim: claim)
            },
            observationContextLoad: { session in
                session.observationContextLoad
            }
        )
        capabilities.sessionRuntime = scope
        capabilities.reusedProcessLostRoute = { await links.reusedProviderProcessLostRoute(for: $0) }
        capabilities.prepareAdoptedRunRoute = { [weak scope, route] session, runID, attemptID, cleanup in
            guard session.runID == runID, !route.isClosing, let scope,
                  let command = try? scope.admit(session: session)
            else { return .refused }
            switch cleanup {
            case nil:
                // A process without registered MCP routing cleanup (for example a non-MCP or
                // reconnected Claude session, or injected test routing) cannot adopt over an
                // active or pending MCP route, nor can turn adoption create or grant one.
                let hasBoundRoute = route.runRouteBindings.withStableMappings {
                    !route.runRouteBindings.connectionIDs(forRunID: runID).isEmpty
                        || route.runRouteBindings.pendingPolicyTokenIDByRunID[runID] != nil
                }
                return hasBoundRoute ? .refused : .unchanged
            case let .registered(receipts):
                guard receipts.contains(where: { !$0.isConsumed && $0.routeOwner === route && $0.routeID == route.identity.routeID && $0.runID == runID })
                else { return .refused }
                // Owning a still-pending cleanup receipt does not mean the process has opened
                // MCP. Leave its route absent; turn adoption cannot issue a connection or grant.
                guard route.runRouteBindings.connectionID(forRunID: runID) != nil else { return .unchanged }
                return route.renewAdoptedProviderAttempt(
                    runID: runID, tabID: session.tabID, writer: command.identity, attemptID: attemptID, receipts: receipts
                ) ? .renewed : .refused
            }
        }
        capabilities.cleanupProviderRun = { [route, runRoutingCleaner] cleanup in
            await Self.performRunRoutingCleanup(
                cleanup, route: route, reason: "claudeNative.providerInitiated",
                cleaner: runRoutingCleaner
            )
        }
        return capabilities
    }

    nonisolated static func cleanRunRouting(_ cleanup: RunRoutingCleanup, routeID: Int, reason: String) async {
        _ = (routeID, reason)
        switch cleanup {
        case let .registered(receipts):
            for receipt in receipts {
                await ServerNetworkManager.shared.cleanupRunRoutingState(ownedBy: receipt)
            }
        }
    }

    private static func performRunRoutingCleanup(
        _ cleanup: RunRoutingCleanup, route: MCPHostRouteResources, reason: String,
        cleaner: RunRoutingCleaner
    ) async {
        switch cleanup {
        case let .registered(receipts):
            precondition(!receipts.isEmpty && receipts.allSatisfy { $0.routeOwner === route }, "Cleanup must retain this exact route's registrations")
        }
        await cleaner(cleanup, route.identity.routeID, reason)
    }

    func cleanupRunRouting(_ cleanup: RunRoutingCleanup, reason: String) async {
        await Self.performRunRoutingCleanup(cleanup, route: route, reason: reason, cleaner: runRoutingCleaner)
    }

    /// Bound/restored startup only. Fresh allocation and cold hydration keep their existing
    /// preparation owners; this path never obtains either authority from a presentation.
    func makeStartupEnvironment(resources: AgentSessionHostStartupResources) throws -> AgentSessionRunStartRuntime.Environment {
        guard resources.origin.writer.scope === scope, resources.isCurrent,
              let execution = scope.execution, let links = scope.linkExecution, links.routeID == routeID
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let composition = AgentModeRunComposition(execution: execution, resources: providerResources, workspace: resources.workspace)
        var environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { resources.context.workspaceID },
            prepareSession: { _ in }, // Already-restored command required by resource construction and every admission.
            availabilityFailure: resources.availabilityFailure,
            bindSession: { session in
                guard resources.origin.writer.session === session, resources.isCurrent else { return nil }
                return .init(sessionID: resources.origin.writer.identity.sessionID, creation: nil)
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: links.commands.input,
            workspacePaths: { resources.workspacePaths },
            inputWorkspace: resources.inputWorkspace,
            initialThreadInput: resources.initialThreadInput,
            composition: { composition }, hostResources: resources
        )
        #if DEBUG
            if w25SnapshotCache.withLock({ $0.testProviderSwitchStart }) != nil {
                environment.test_startOverride = { [weak self] session, augmented, original in
                    guard let override = self?.w25SnapshotCache.withLock({ $0.testProviderSwitchStart }) else { return false }
                    await override(session, augmented, original)
                    return true
                }
            }
        #endif
        return environment
    }

    func makeStartupLaunch(resources: AgentSessionHostStartupResources) throws -> AgentSessionRunContinuationRuntime.Launch {
        let environment = try makeStartupEnvironment(resources: resources)
        guard let links = scope.linkExecution else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        return .init { [startup = scope.startup, claudeCoordinator] session, instruction, outcome in
            _ = await startup.start(
                session: session, initialMessage: instruction.providerText,
                attachments: instruction.followUpAttachments, taggedFileAttachments: instruction.followUpTags,
                directStartOptions: instruction.followUpOptions,
                startOutcome: outcome, claudeCoordinator: claudeCoordinator, links: links, environment: environment
            )
        }
    }

    func installCodexRuntime(
        _ coordinator: CodexAgentModeCoordinator,
        routeID: Int,
        approvalStore: ApplyEditsApprovalStore,
        links: AgentSessionLinkExecutionRuntime,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler
    ) {
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        coordinator.installInteractionRuntime(interactions)
        interactions.observer = coordinator
        coordinator.installPersistenceRuntime(scope.persistence)
        coordinator.installAttachmentRuntime(scope.attachments)
        coordinator.installMCPRuntime(scope.mcp)
        coordinator.installUsageRuntime(scope.usage)
        coordinator.installPresentationRuntime(scope.presentation)
        coordinator.installLinkExecutionRuntime(links)
        coordinator.installExecutionServices(drafts: scope.drafts, mcpServerEnabler: mcpServerEnabler)
    }

    /// Still inside the terminal barrier: neither queued composer nor direct input can start yet.
    static func settleNextModel(
        for session: AgentTabSession, revision: AgentRunTerminalCommitRevision, publication: AgentRunTerminalPublicationResult,
        codex: CodexAgentModeCoordinator? = nil
    ) async {
        guard let pending = session.nextModel, pending.owner == revision.ownership else { return }
        session.nextModel = nil
        let stop = AgentRunStartStopFence(session: session)
        func matchesTerminal() -> Bool {
            !Task.isCancelled && stop.permitsStart(of: session) && session.terminalCommitInProgress
                && session.lastTerminalCommitRevision?.commitID == revision.commitID
                && session.activeRunOwnership == nil && session.runState == .completed
                && session.currentTurnRequestID == pending.turnID
        }
        guard case .accepted = publication, revision.terminalState == .completed,
              revision.successorKind == nil || revision.successorKind == .relatedFollowUp,
              revision.providerSuccessorID == nil || (revision.successorKind == .relatedFollowUp && codex != nil),
              matchesTerminal(), let commit = await pending.prepare(session), matchesTerminal() else { return }
        if revision.providerSuccessorID != nil {
            codex?.promoteFallbackModel(for: session, revision: revision, commit: commit)
        } else {
            _ = commit()
        }
    }

    func makeExecution(
        dependencies: AgentModeRunService.Dependencies,
        inputEnvironmentForSession: @escaping @AgentSessionActor (AgentTabSession) -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        sessionTitle: @escaping @AgentSessionActor (AgentTabSession) -> String,
        prepareLaunch: @escaping @AgentSessionActor () -> AgentSessionRunContinuationRuntime.Launch?,
        perfRecorder: any AgentModePerfRecording
    ) -> AgentModeRunService {
        let inputEnvironmentForSession = workspaceActivation == nil ? inputEnvironmentForSession : makeCanonicalInputEnvironment()
        guard let interactions = scope.installedInteractions, let links = scope.linkExecution else {
            preconditionFailure("Compose interaction and link runtimes before run execution")
        }
        links.codexCoordinator = codexCoordinator
        links.activeMCPToolProbe = { [tools = route.toolExecutionRuntime] in tools.hasActiveToolExecutions(runID: $0) }
        let persistence = scope.persistence
        let publication = scope.mcp
        let observation = scope.observation
        let prepareContinuation: @AgentSessionActor (AgentTabSession) -> AgentSessionRunContinuationRuntime.Launch? = if workspaceActivation != nil {
            { [weak self] in self?.makeCanonicalContinuationLaunch(for: $0) }
        } else {
            { _ in prepareLaunch() }
        }
        let hooks = AgentModeRunService.Hooks(
            usage: scope.usage.makeRunHooks(scheduleSave: { persistence.scheduleSave(for: $0) }),
            attachments: scope.attachments.makeRunHooks(),
            presentation: scope.presentation.makeRunHooks(),
            bindingObservation: publication.makeBindingObservationHooks(
                providerResolvedDefaultModel: { [handoff = scope.handoff] session, rowID, previousModel, ownership in
                    handoff.providerSwitchSummaryResolvedSourceModel(
                        session, rowID: rowID, previousModel: previousModel, ownership: ownership
                    )
                }
            ),
            queuedWorkRecovery: scope.drafts.makeRunHooks(),
            persistence: persistence.makeRunHooks(),
            transcript: scope.stream.makeRunHooks(),
            providerInput: links.makeProviderInputHooks(environmentForSession: inputEnvironmentForSession, sessionTitle: sessionTitle),
            interactions: interactions.makeRunHooks(),
            terminalSettlement: .init(
                prepareTerminalPublication: { observation.prepareTerminalPublication(for: $0) },
                makeTerminalPublicationEnvelope: { session, ownership, terminalState, providerRunID, failureReason in
                    publication.makeTerminalPublicationEnvelope(
                        for: session, ownership: ownership, terminalState: terminalState,
                        providerRunID: providerRunID, failureReason: failureReason
                    )
                },
                publishTerminalCommit: { session, revision, successorKind in
                    await links.drainPendingSendEffects(for: session)
                    let result = await publication.publishTerminalCommit(revision, successorKind: successorKind, for: session)
                    await AgentSessionRuntimeHost.settleNextModel(
                        for: session, revision: revision, publication: result, codex: links.codexCoordinator
                    )
                    return result
                },
                onSelfCompactTerminalSettled: { [worktrees = scope.worktrees, handoff = scope.handoff] session, revision, result, teardownSettled in
                    links.agentSelfCompactTerminalSettled(
                        session: session, revision: revision, publication: result, teardownSettled: teardownSettled
                    )
                    links.providerSwitchRunSettled(session, revision: revision, publication: result)
                    handoff.settleProviderSwitchSummary(session)
                    worktrees.selfWorktreeRelocationTerminalSettled(
                        session: session, revision: revision, publication: result, teardownSettled: teardownSettled
                    )
                    handoff.turnSettled(session, state: revision.terminalState)
                }
            ),
            continuation: scope.continuation.makeRunHooks(prepareSessionLaunch: prepareContinuation),
            prepareForCancellation: { session, intent, origin in
                interactions.prepareRunCancellation(session: session, intent: intent, origin: origin, links: links)
            },
            oracleCancellationDrain: { $0.oracleBackgroundDrain }
        )
        let toolTrackingHooks = scope.stream.makeToolTrackingHooks()
        claudeCoordinator.toolTrackingHooks = toolTrackingHooks
        scope.stream.codexCoordinator = codexCoordinator
        precondition(dependencies.windowID == routeID, "Execution must use the composed host route")
        var dependencies = dependencies
        #if DEBUG
            let ownsRouting = !usesInjectedTestRouting
        #else
            let ownsRouting = true
        #endif
        dependencies.routingOwner = ownsRouting ? route : nil
        if ownsRouting {
            dependencies.originatingContextSource = { [weak self, originatingContextSource] in
                guard let self else { return originatingContextSource }
                return workspaceActivation == nil ? nil : originatingContextSource
            }
        } else {
            dependencies.originatingContextSource = nil
        }
        let execution = AgentModeRunService(
            dependencies: dependencies,
            hooks: hooks,
            toolTrackingHooks: toolTrackingHooks,
            antigravityHostIsDrained: { [tools = route.toolExecutionRuntime, windowID = routeID] runID in
                !tools.hasActiveToolExecutions(runID: runID)
                    && !ServerNetworkManager.shared.hasPendingToolCardObservations(windowID: windowID, runID: runID)
            },
            perfRecorder: perfRecorder
        )
        installWorktreeEffects(
            execution: execution, links: links, interactions: interactions,
            environment: inputEnvironmentForSession, sessionTitle: sessionTitle
        )
        installCanonicalContinuationLauncher()
        return execution
    }

    #if DEBUG
        /// Existing fixtures keep their injected provider controllers, but use the same scope owner.
        @MainActor
        init(
            route: MCPHostRouteResources,
            codexCoordinator: CodexAgentModeCoordinator, claudeCoordinator: ClaudeAgentModeCoordinator,
            providerResources: AgentRunProviderComposition,
            runRoutingCleaner: @escaping RunRoutingCleaner, runToolCanceller: @escaping RunToolCanceller,
            activeAgentRunWaitDrain: CodexAgentRunWaitDrain? = nil,
            providerBindingService: AgentModeProviderBindingService? = nil,
            usesInjectedTestRouting: Bool = false
        ) {
            precondition(!route.isLeaseManaged, "Inject leased hosts through the production initializer")
            scope = AgentSessionRuntimeStore.shared.makeDeferredScope()
            self.route = route
            releaseExecutionRoute = nil
            self.usesInjectedTestRouting = usesInjectedTestRouting
            self.runRoutingCleaner = runRoutingCleaner
            self.runToolCanceller = runToolCanceller
            self.codexCoordinator = codexCoordinator
            self.claudeCoordinator = claudeCoordinator
            self.providerResources = providerResources
            modelRouterSettingsStore = .shared
            claudeControllerFactory = nil
            pendingActiveAgentRunWaitDrain = activeAgentRunWaitDrain
            self.providerBindingService = providerBindingService ?? AgentModeProviderBindingService()
            Task { @AgentSessionActor [weak self] in
                self?.finishBootstrapSetupIfNeeded()
            }
        }
    #endif
}

extension AgentSessionRuntimeHost {
    private func observeProviderPermissionPreferences() {
        // Arrives on the thread that changed the setting. Read the setting there, so a rapid off/on
        // is not missed, and queue the revocation on the actor before the setter returns: a run
        // started later comes after it. Every admission also reads the setting itself.
        computerUseObservation = NotificationCenter.default.publisher(for: .codexComputerUseDidChange)
            .sink { @Sendable [weak self] _ in
                guard !CodexComputerUseWorkflow.isEnabled else { return }
                Task { @AgentSessionActor [weak self] in self?.handleCodexComputerUseDisabled() }
            }
        guard let secureStore = providerBindingService.preferences.securePermissions else { return }
        providerPermissionObservation = NotificationCenter.default
            .publisher(for: .agentPermissionSecureStoreDidChange, object: secureStore)
            .compactMap { @Sendable notification -> AgentProviderBindingID? in
                let domain = notification.userInfo?[AgentPermissionSecureStoreNotificationKey.domain] as? String
                switch domain.flatMap(AgentPermissionSecureDomain.init(rawValue:)) {
                case .claude: return .claude
                case .antigravity: return .antigravity
                case .codex: return .codex
                case .openCode: return .openCode
                case .cursor: return .cursor
                default: return nil
                }
            }
            .sink { @Sendable [weak self] providerID in
                // Queued before the setter returns, like the revocation above.
                Task { @AgentSessionActor [weak self] in self?.handleSecureProviderPermissionChange(providerID) }
            }
    }

    private func handleCodexComputerUseDisabled() {
        for session in scope.sessions.values where session.isCodexComputerUseArmed || session.codexComputerUseArmingRequestID != nil
            || session.codexControllerFeatureState?.computerUseEnabled == true
        {
            session.codexController?.revokeComputerUseAutoApproval()
            session.codexComputerUseArmingRequestID = nil
            let releaseAdmission = session.holdCodexComputerUseAdmission()
            scope.retainMessageEffect(for: session) { [self] in
                defer {
                    releaseAdmission()
                    scope.presentation.requestUIRefresh(for: session, urgent: true)
                }
                await codexCoordinator.revokeCodexComputerUse(session: session, reason: "setting-off")
            }
        }
    }

    private func handleSecureProviderPermissionChange(_ providerID: AgentProviderBindingID) {
        switch providerID {
        case .codex, .openCode, .cursor:
            // A window tells only the workspace it shows. Chats in the others hear about the change here.
            _ = w25_providerPreferenceDidChange(providerID, bumpProviderBindingRevision: true, currentTabID: nil)
        default:
            providerBindingService.bumpRevision(for: providerID)
            applyProviderPermissionPreferenceChange(providerID)
        }
    }

    func applyProviderPermissionPreferenceChange(_ providerID: AgentProviderBindingID) {
        for session in scope.sessions.values where session.selectedAgent.providerBindingID == providerID && session.permissionProfile == .userConfigured {
            applyProviderPermissionChange(to: session, allowPrivilegeIncrease: true)
        }
    }

    func applyPermissionProfileChange(to session: AgentTabSession) {
        applyProviderPermissionChange(to: session, allowPrivilegeIncrease: false)
    }

    private func applyProviderPermissionChange(to session: AgentTabSession, allowPrivilegeIncrease: Bool) {
        guard let membership = scope.membership(of: session), membership.isCurrent else { return }
        switch session.selectedAgent.providerBindingID {
        case .claude:
            claudeCoordinator.handlePermissionPreferencesChanged(for: session, allowPrivilegeIncrease: allowPrivilegeIncrease)
        case .antigravity:
            providerBindingService.applyAntigravityPermissionPreferences(
                to: session, scope: scope, membership: membership.identity, allowPrivilegeIncrease: allowPrivilegeIncrease
            )
        default:
            break
        }
    }

    var effectiveWorkflowRouteToolSupport: MCPRouteToolSupport {
        if !isCanonicalIndependentHost, workspaceActivation == nil {
            #if DEBUG
                return .unrestricted
            #else
                return .none
            #endif
        }
        guard !route.isClosing else { return .none }
        return route.catalogRouteToolSupport ?? MCPIndependentHostCapabilities.independentRouteToolSupport
    }
}
