import Combine
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

/// Lock-backed mirror of per-window `AgentModeViewModel.runtimeSessionStore.id` and
/// `ownerValidatedSessionIndex` worktree summaries so synchronous `@AgentSessionActor`
/// `SessionAdminWindowsWorktreeHost` queries never hop to `@MainActor`.
final class W25WindowSessionWorktreeCache: Sendable {
    static let shared = W25WindowSessionWorktreeCache()

    private struct WindowRecord {
        var scopeID: UUID
        var worktreeSummariesBySessionID: [UUID: [AgentSessionWorktreeBindingSummary]]
    }

    private struct State {
        var recordsByViewModelID: [ObjectIdentifier: WindowRecord] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @MainActor
    enum ObserverStore {
        private final class WeakBox {
            weak var object: AgentModeViewModel?
            init(_ object: AgentModeViewModel) {
                self.object = object
            }
        }

        private static var entries: [ObjectIdentifier: (owner: WeakBox, cancellables: Set<AnyCancellable>)] = [:]

        static func register(viewModel: AgentModeViewModel) {
            let key = ObjectIdentifier(viewModel)
            refresh(viewModel: viewModel, key: key)
            pruneDeadObservers()
            var cancellables: Set<AnyCancellable> = []
            viewModel.sessionIndexStore.objectWillChange
                .sink { [weak viewModel] _ in
                    Task {
                        guard let viewModel else {
                            unregister(key: key)
                            return
                        }
                        refresh(viewModel: viewModel, key: key)
                    }
                }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: .agentSessionBindingDidChange)
                .sink { [weak viewModel] _ in
                    Task {
                        guard let viewModel else {
                            unregister(key: key)
                            return
                        }
                        refresh(viewModel: viewModel, key: key)
                    }
                }
                .store(in: &cancellables)
            entries[key] = (WeakBox(viewModel), cancellables)
        }

        private static func unregister(key: ObjectIdentifier) {
            entries.removeValue(forKey: key)
            W25WindowSessionWorktreeCache.shared.state.withLock {
                $0.recordsByViewModelID.removeValue(forKey: key)
            }
        }

        private static func pruneDeadObservers() {
            let dead = entries.compactMap { $0.value.owner.object == nil ? $0.key : nil }
            for key in dead {
                unregister(key: key)
            }
        }

        private static func refresh(viewModel: AgentModeViewModel, key: ObjectIdentifier) {
            let scopeID = viewModel.runtimeSessionStore.id
            var summaries: [UUID: [AgentSessionWorktreeBindingSummary]] = [:]
            for (id, entry) in viewModel.ownerValidatedSessionIndex where !entry.worktreeBindingSummaries.isEmpty {
                summaries[id] = entry.worktreeBindingSummaries
            }
            W25WindowSessionWorktreeCache.shared.state.withLock { state in
                state.recordsByViewModelID[key] = WindowRecord(
                    scopeID: scopeID,
                    worktreeSummariesBySessionID: summaries
                )
            }
        }
    }

    func scopeID(for viewModel: AgentModeViewModel) -> UUID? {
        let key = ObjectIdentifier(viewModel)
        return state.withLock { $0.recordsByViewModelID[key]?.scopeID }
    }

    func worktreeSummaries(for viewModel: AgentModeViewModel, sessionID: UUID) -> [AgentSessionWorktreeBindingSummary]? {
        let key = ObjectIdentifier(viewModel)
        return state.withLock { $0.recordsByViewModelID[key]?.worktreeSummariesBySessionID[sessionID] }
    }
}

/// Lock-backed admission mirror shared by `@MainActor` `HostContextBuilderRun` subclasses so
/// `MCPDiscoveryRegistration.accepts(_:)` can evaluate admission off-main without touching `@MainActor`.
final class W25DiscoveryAdmissionMirror: Sendable {
    private struct State {
        var admittedConnectionID: UUID?
        var detachedConnectionID: UUID?
        var closedDiscovery = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func sync(admittedConnectionID: UUID?, detachedConnectionID: UUID?, closedDiscovery: Bool) {
        state.withLock { state in
            state.admittedConnectionID = admittedConnectionID
            state.detachedConnectionID = detachedConnectionID
            state.closedDiscovery = closedDiscovery
        }
    }

    func resetConnectionForReplacement() {
        state.withLock { state in
            state.admittedConnectionID = nil
            state.detachedConnectionID = nil
        }
    }

    func markClosed() {
        state.withLock { state in
            state.closedDiscovery = true
        }
    }

    func admits(_ connectionID: UUID) -> Bool {
        state.withLock { state in
            !state.closedDiscovery
                && state.admittedConnectionID == connectionID
                && state.detachedConnectionID == nil
        }
    }
}

/// `@MainActor` bridge for `@AgentSessionActor`-destined host composition files.
/// Keeps `@MainActor` UI, settings, and Oracle adapters out of files slated for the W4 flip.
@MainActor
enum W25AppHostMainActorBridge {
    nonisolated static func wrapMainActorAsyncBool(
        _ check: (@Sendable () async -> Bool)?
    ) -> (@MainActor @Sendable () async -> Bool)? {
        check.map { check in
            { @MainActor in await check() }
        }
    }

    static func copyContext(
        workspace: WorkspaceModel,
        selectedPromptIDs: [UUID]
    ) async throws -> CapturedSelectionContext {
        try CapturedSelectionContext(
            workspaceID: workspace.id,
            preset: workspace.copyPresetId.flatMap(CopyPresetManager.shared.preset(with:)) ?? BuiltInCopyPresets.standard,
            customizations: workspace.copyCustomizations,
            selectedPromptIDs: selectedPromptIDs,
            settings: .shared
        )
    }

    static func askUserResponseValue(
        _ response: AgentAskUserResponse,
        includeLegacyResponse: Bool
    ) async -> Value {
        MCPAskUserToolProvider.askUserResponseValue(response, includeLegacyResponse: includeLegacyResponse)
    }

    static func publishCanonicalOversightMetadata(_ snapshots: [DomainWorkspaceSnapshot]) async {
        WindowStatesManager.shared.publishCanonicalOversightMetadata(snapshots)
    }

    static func schedulePreparedOversightCleanup() async {
        WindowStatesManager.shared.schedulePreparedOversightCleanup()
    }

    static func liveWindows() async -> [WindowState] {
        WindowStatesManager.shared.allWindows
    }

    static func recordPreparedOversightConsentPair(
        observer: UUID,
        target: UUID,
        sourceScopeID: UUID?
    ) async {
        WindowStatesManager.shared.preparedOversightConsentPairs[target, default: []].update(
            with: .init(observerSessionID: observer, targetSessionID: target, sourceScopeID: sourceScopeID)
        )
    }

    static func observeAgentHostDrainRecovery(_ drain: AgentSessionHostDrainRuntime) async {
        WindowStatesManager.shared.observeAgentHostDrainRecovery(drain)
    }

    static func makeSavedSessionProviderSettings() async throws -> APISettingsViewModel {
        let keys = WindowStatesManager.shared.keyManager
        let settings = APISettingsViewModel(aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys)
        // An approved delivery can dispatch as soon as the writer is published. Ready the app
        // settings before then; a stuck load must not hold the requester, route or writer.
        let ready = await settings.awaitInitialAgentProviderSettings(until: .now.advanced(by: .seconds(8)))
        try Task.checkCancellation()
        guard ready else { throw AgentSavedSessionTargetLoader.Failure.providerSettingsUnavailable }
        return settings
    }

    static func submitHumanTurnOnViewModel(
        window: WindowState,
        tabID: UUID,
        session: AgentTabSession,
        text: String,
        draftOrigin: AgentComposerSubmitAttempt.DraftOrigin,
        peerInput: (any AgentPeerComposerInput)?
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        let vm = window.agentModeViewModel
        guard let target = vm.makeComposerSubmitTarget(tabID: tabID, session: session),
              target.route == .existingAgentSession
        else {
            return .blocked(message: "The session changed before Send.")
        }
        return await vm.submitUserTurnCreatingSessionIfNeeded(
            text: text,
            target: target,
            draftOrigin: draftOrigin,
            peerInput: peerInput,
            createAndActivateSessionTab: { nil }
        )
    }

    static func cancelHumanRunOnViewModel(
        window: WindowState,
        target: AgentRunCancelTarget
    ) async -> Bool {
        await window.agentModeViewModel.cancelAgentRun(target: target, completion: .terminalPublished)
    }

    static func sharedGlobalSettingsStore() async -> GlobalSettingsStore {
        GlobalSettingsStore.shared
    }

    static func sharedSkillCatalogEntries() async -> AgentSkillCatalog.Entries {
        await AppDomainRuntimeComposition.shared.skillCatalogEntries
    }

    static func workspaceRuntimeRegistry(for domain: MCPDomainRuntime) async -> WorkspaceRuntimeRegistry {
        AppDomainRuntimeComposition.shared.workspaceRuntimeRegistry(for: domain)
    }

    static func loadableRepoPaths(for workspace: WorkspaceModel) async -> [String] {
        WorkspaceManagerViewModel.loadableRepoPaths(for: workspace)
    }

    static func allocateHostRouteIdentity() async -> MCPHostRouteIdentity {
        MCPRouteIdentityAllocator.allocateHost()
    }

    static func makeSessionIndexStore(workspace: WorkspaceModel) async -> AgentWorkspaceSessionIndexStore {
        let store = AgentWorkspaceSessionIndexStore()
        store.receiveWorkspaceSwitchNotification(workspace)
        return store
    }

    static func acquireAPISettingsLease(from settings: APISettingsViewModel) async -> APISettingsRuntimeLease? {
        APISettingsRuntimeLease.acquire(from: settings)
    }

    static func releaseAPISettingsLease(_ lease: APISettingsRuntimeLease) async {
        lease.release()
    }

    static func isLatestSessionIndexOwner(
        _ owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner,
        in store: AgentWorkspaceSessionIndexStore
    ) async -> Bool {
        store.latestSessionIndexOwner == owner
    }

    static func projectAgentInspectionPresence(_ value: Value) async -> Value {
        AgentInspectionPresence.project(value)
    }

    static func overseerWorkspaceOpenIneligible() async -> Value {
        OverseerWorkspaceOpen.ineligible
    }

    static func agentModeRuntimeScope(of viewModel: AgentModeViewModel) async -> AgentSessionRuntimeStore.Scope {
        viewModel.runtimeSessionStore
    }

    static func agentModeReadRuntime(
        of viewModel: AgentModeViewModel
    ) async -> (scope: AgentSessionRuntimeStore.Scope, mcp: AgentSessionMCPRuntime) {
        let scope = viewModel.runtimeSessionStore
        return (scope, await scope.mcp)
    }

    static func discoveryAccepts(_ discovery: AppHostContextBuilderRun, connectionID: UUID) async -> Bool {
        discovery.accepts(connectionID)
    }

    static func discoveryTab(_ discovery: AppHostContextBuilderRun) async -> ComposeTabState {
        discovery.tab
    }

    static func discoveryIsCurrent(_ discovery: AppHostContextBuilderRun?) async -> Bool {
        discovery?.current ?? false
    }

    static func discoveryReviewTargetResolution(
        _ discovery: AppHostContextBuilderRun
    ) async -> ContextBuilderReviewTargetResolution {
        discovery.workspaceContext.reviewTargetResolution
    }

    static func discoveryAdoptPublishedCapability(
        _ discovery: AppHostContextBuilderRun,
        capability: SelectedGitArtifactCapability
    ) async {
        discovery.workspaceContext.adoptPublishedCapability(capability)
    }

    static func discoveryReviewGitArtifactCapability(
        _ discovery: AppHostContextBuilderRun
    ) async -> SelectedGitArtifactCapability? {
        discovery.workspaceContext.reviewGitContext.artifactCapability
    }

    #if DEBUG
        static var discoveryFactories: [ObjectIdentifier: AgentSessionRuntimeHost.DiscoveryProviderFactory] = [:]
    #endif

    static func restrictMCPAgentDiscoveryToRoleLabels(
        store: GlobalSettingsStore,
        workspaceID: UUID
    ) async -> Bool {
        store.effectiveAgentModelsProfile(workspaceID: workspaceID).restrictMCPAgentDiscoveryToRoleLabels
    }

    static func contextBuilderQuestionTimeoutSeconds(store: GlobalSettingsStore) async -> TimeInterval {
        store.contextBuilderBehaviorSettings().questionTimeoutSeconds
    }

    static func agentModeAvailabilityContext(
        settings: APISettingsViewModel
    ) async -> AgentModelCatalog.AvailabilityContext {
        settings.agentModeAvailabilityContext
    }

    static func captureOracleHistoryAdmission(workspaceID: UUID) async throws -> OracleHistoryAdmission.Ticket {
        try OracleHistoryAdmission.shared.capture(workspaceID: workspaceID)
    }

    static func backgroundControl(for history: OracleConversationHistory) async -> OracleBackgroundControl {
        history.backgroundControl(store: AppDomainRuntimeComposition.shared.oracleConversationStore)
    }

    static func readOracleLog(
        history: OracleConversationHistory,
        args: [String: Value],
        revalidate: @escaping @Sendable () async throws -> Void
    ) async throws -> [String: Value] {
        try await history.readLog(
            args: args,
            store: AppDomainRuntimeComposition.shared.oracleConversationStore,
            revalidate: { try await revalidate() }
        )
    }

    static func validateDiscoveryToolSupport(_ run: HostContextBuilderRun, toolName: String) async -> Bool {
        run.toolSupport.supports(toolName: toolName)
    }

    static func discoveryQuestionTimeout(_ run: HostContextBuilderRun) async -> TimeInterval? {
        run.toolSupport.supports(toolName: MCPWindowToolName.askUser)
            ? run.authority.configuration.runBehavior.questionTimeoutSeconds
            : nil
    }

    static func prepareStartWorktree(
        request: AgentMCPStartWorktreeCoordinator.Request,
        sessionID: UUID,
        files: WorkspaceFileContextStore,
        fallbackPath: String?,
        roots: [WorkspaceRootRef],
        requireCurrent: @escaping @Sendable () async throws -> Void,
        bindings: @escaping @Sendable () -> [AgentSessionWorktreeBinding],
        transition: @escaping @Sendable (
            [AgentSessionWorktreeBinding], WorktreeStartupContext?, [String: WorkspaceRootMaterializationHint]
        ) async throws -> Void
    ) async throws {
        let coordinator = AgentMCPStartWorktreeCoordinator(
            operationName: "agent_run.start", vcsService: .shared, gitTargetResolver: .init(),
            startupPhaseEventSink: AppWorktreeStartupPhaseEventSink()
        )
        try await coordinator.prepare(request: request, authority: .init(
            sessionID: sessionID,
            files: files,
            requireCurrent: { try await requireCurrent() },
            roots: { (fallbackPath, roots) },
            primaryRoot: { fallbackPath },
            bindings: { bindings() },
            transition: { nextBindings, context, hints in
                try await transition(nextBindings, context, hints)
            },
            // Canonical transitions publish the root projection with the binding. If those
            // exact roots did not survive, refuse rather than installing an unfenced fallback.
            materialize: { _ in false }
        ))
    }

    static func executeWorkspaceOpen(
        route: MCPHostRouteResources,
        scope: AgentSessionRuntimeStore.Scope,
        scopeID: UUID,
        sessionObjectID: ObjectIdentifier,
        attachment: AgentSessionPresentationRuntime.Attachment?,
        authority: DomainWorkspaceAuthorityClient,
        originConnection: MCPHostRouteResources.FileReadConnection,
        selector: SessionAdminMCPToolService.WorkspaceSelector,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        metadata: MCPRequestMetadata
    ) async throws -> Value {
        let window = attachment.flatMap { attachment in
            WindowStatesManager.shared.allWindows.first {
                !$0.isClosing && $0.nsWindow != nil
                    && $0.agentModeViewModel.presentsRuntimeScope(scope)
                    && $0.agentModeViewModel.runPresentationAttachments[sessionObjectID] == attachment
            }
        }
        let opener = OverseerWorkspaceOpen(
            route: route,
            window: window,
            client: authority,
            callerIsCurrent: { endpoint in
                guard route.hasCurrentModelCatalogRoute,
                      route.fileReadConnectionIsCurrent(originConnection),
                      let entry = AgentSessionRuntimeStore.shared.directory.snapshot.entry(
                          scopeID: scopeID, tabID: endpoint.tabID
                      )
                else { return false }
                return !entry.isRetiring
                    && entry.sessionID == endpoint.sessionID
                    && entry.workspaceID == endpoint.workspaceID
                    && entry.bindingGeneration == endpoint.persistentBindingGeneration
                    && entry.runState.isActive
            },
            presentationIsCurrent: {
                guard let window, let attachment else { return false }
                guard let entry = AgentSessionRuntimeStore.shared.directory.snapshot.entry(
                    scopeID: scopeID, tabID: endpoint.tabID
                ), !entry.isRetiring else { return false }
                return window.agentModeViewModel.presentsRuntimeScope(scope)
                    && window.agentModeViewModel.runPresentationAttachments[sessionObjectID] == attachment
            }
        )
        return try await opener.execute(selector: selector, endpoint: endpoint, metadata: metadata)
    }
}

/// `@MainActor` adapter owning `OracleConversationExecution` instances for host Oracle sends.
@MainActor
final class HostOracleExecutionAdapter {
    private let foreground: OracleConversationExecution
    private let retained: OracleConversationExecution

    private init(foreground: OracleConversationExecution, retained: OracleConversationExecution) {
        self.foreground = foreground
        self.retained = retained
    }

    static func make(
        workspace: WorkspaceModel,
        chatSelection: [UUID]?,
        settings: APISettingsViewModel,
        history: OracleConversationHistory,
        files: WorkspaceFileContextStore,
        requireCurrent: @escaping @Sendable () async throws -> Void,
        requireRetained: @escaping @Sendable () async throws -> Void
    ) async -> HostOracleExecutionAdapter {
        let resolver = OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: settings.oracleModelIsAvailable,
            capturePromptConfiguration: { preset, mode in
                try OraclePromptPackaging.configuration(
                    preset: preset, mode: mode, workspace: workspace, chatSelection: chatSelection
                )
            }
        )
        let runtime = OracleHeadlessRuntime(aiQueriesService: settings.aiQueriesService)
        let store = AppDomainRuntimeComposition.shared.oracleConversationStore
        let groupRuntime = AppDomainRuntimeComposition.shared.oracleGroupRuntime
        let foreground = OracleConversationExecution(
            store: store, groupRuntime: groupRuntime, history: history, resolver: resolver, runtime: runtime,
            files: files, requireCurrent: { try await requireCurrent() }
        )
        let retained = OracleConversationExecution(
            store: store, groupRuntime: groupRuntime, history: history, resolver: resolver, runtime: runtime,
            files: files, requireCurrent: { try await requireRetained() }
        )
        return HostOracleExecutionAdapter(foreground: foreground, retained: retained)
    }

    func send(_ args: [String: Value], context: OracleSendTabContext) async throws -> [String: Value] {
        try await foreground.send(args, context: context)
    }

    func prepareBackground(
        _ args: [String: Value],
        context: OracleSendTabContext
    ) async throws -> OracleBackgroundControl.Prepared {
        try await foreground.prepareBackground(args, context: context, worker: retained)
    }
}

#if DEBUG
    @MainActor
    extension AgentSessionRuntimeHost {
        typealias DiscoveryProviderFactory = (
            ContextBuilderResolvedRunAuthority,
            MCPRunRoutingCleanupReceipt,
            @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt
        ) -> HeadlessAgentProvider

        var discoveryProviderForTesting: DiscoveryProviderFactory? {
            get { W25AppHostMainActorBridge.discoveryFactories[ObjectIdentifier(self)] }
            set { W25AppHostMainActorBridge.discoveryFactories[ObjectIdentifier(self)] = newValue }
        }
    }
#endif
