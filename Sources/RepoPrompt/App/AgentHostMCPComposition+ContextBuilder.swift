import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension AgentSessionRuntimeHost {
    private static var activeDiscoveryOrigins: [UUID: HostFileInvocation] = [:]

    func hostDiscoveryOrigin(for runID: UUID) -> HostFileInvocation? {
        Self.activeDiscoveryOrigins[runID]
    }

    func executeHostContextBuilder(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let request = try MCPContextBuilderRequest(args)
        guard args["context_id"] == nil, args["_tabID"] == nil else {
            throw MCPError.invalidParams("Agent context_builder uses the originating connection's context and cannot override context_id.")
        }
        let parent = try route.fileReadConnection(metadata: invocation.metadata)
        guard await ServerNetworkManager.shared.runPurpose(for: parent.connectionID) == .agentModeRun else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let readHandle = try await route.fileReadHandle(for: parent)
        let highWater = try await route.readSideEffectCoordinator.highWaterRevision(for: readHandle, effectClass: .selection)
        try await route.readSideEffectCoordinator.drain(handle: readHandle, effectClass: .selection, through: highWater)
        guard route.fileReadConnectionIsCurrent(parent) else { throw MCPFileToolAuthorityFailure.superseded }
        let origin = try await captureHostFileInvocation(invocation)
        guard let activation = workspaceActivation, let settings = activation.providerSettings, let runID = parent.runID else {
            throw MCPFileToolAuthorityFailure.unavailable
        }
        let workspace = try WorkspaceModel.sessionWorkspace(from: origin.lease.snapshot.document)
        let identity = WorkspaceSelectionIdentity(workspaceID: workspace.id, tabID: origin.tab.id)
        let initial = MCPTabContextSnapshot(
            tabID: origin.tab.id,
            windowID: routeID,
            workspaceID: workspace.id,
            promptText: origin.tab.promptText,
            selection: origin.tab.selection,
            selectionRevision: origin.contextRevision(in: origin.lease.snapshot),
            selectedMetaPromptIDs: origin.tab.selectedMetaPromptIDs,
            selectedContextBuilderPromptIDs: origin.tab.contextBuilder.selectedContextBuilderPromptIDs,
            tabName: origin.tab.name,
            runID: runID,
            activeAgentSessionID: origin.command.identity.sessionID,
            worktreeBindings: parent.lookupSource.worktreeBindings,
            frozenLookupContext: origin.lookup,
            explicitlyBound: false
        )
        let destination = try request.exportResponse ? GeneratedOracleExportFileWriter.makeOracleExportDestination(
            workspaceID: workspace.id, repoPaths: origin.lease.snapshot.document.metadata.canonicalLoadableRepoPaths, windowID: routeID, tabID: identity.tabID, lookupContext: origin.lookup
        ) : nil
        let context = try await ContextBuilderWorkspaceContext.resolved(
            snapshot: initial,
            workspaceID: workspace.id,
            parentAgentSessionID: origin.command.identity.sessionID,
            bindings: parent.lookupSource.worktreeBindings,
            workspaceRepoPaths: origin.lease.snapshot.document.metadata.canonicalLoadableRepoPaths,
            workspaceDirectoryPath: WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: route.workspaceStorageDirectory).path,
            lookupContext: origin.lookup,
            store: origin.lease.resources.files
        )
        try await context.validateReviewTargetAvailability(store: origin.lease.resources.files)
        let chatSelection: [UUID]?
        if request.responseType?.wantsResponse == true, let chatID = origin.tab.activeChatSessionID {
            let data = ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory)
            chatSelection = try await data.activeOraclePromptSelection(chatID: chatID, tabID: origin.tab.id, workspace: workspace)
        } else {
            chatSelection = nil
        }
        let copyContext = try await origin.copyContext(workspace: workspace)
        let targetIsActive = scope.installedInteractions != nil
        let sessionObjectID = ObjectIdentifier(origin.command.writer.session)
        let descriptor = AppHostContextBuilderRun.OriginDescriptor(
            host: self,
            hostObjectID: ObjectIdentifier(self),
            route: route,
            tab: origin.tab,
            files: origin.lease.resources.files,
            lookup: origin.lookup,
            connection: origin.connection,
            commandIdentity: origin.command.identity,
            lease: origin.lease,
            sessionObjectID: sessionObjectID,
            runID: runID,
            requireCurrent: origin.requireCurrent
        )
        return try await AppHostContextBuilderRun.execute(
            request: request,
            invocation: invocation,
            workspace: workspace,
            identity: identity,
            initial: initial,
            destination: destination,
            context: context,
            chatSelection: chatSelection,
            copyContext: copyContext,
            settings: settings,
            global: modelRouterSettingsStore,
            targetIsActive: targetIsActive,
            descriptor: descriptor,
            register: { [weak self] run in
                guard let self else { throw MCPFileToolAuthorityFailure.superseded }
                try await registerDiscoveryRun(run, origin: origin, sessionObjectID: sessionObjectID)
            },
            unregister: { [weak self] runID in
                await self?.unregisterDiscoveryRun(runID: runID)
            }
        )
    }

    private func registerDiscoveryRun(
        _ run: AppHostContextBuilderRun,
        origin: HostFileInvocation,
        sessionObjectID: ObjectIdentifier
    ) throws {
        guard !route.contextBuilderRuns.values.contains(where: { $0.blocksSettlement(of: sessionObjectID) }) else {
            throw MCPError.invalidRequest("Context Builder is already running for this Agent session")
        }
        // Switching the feature off cancels this task, which validation above may not have noticed.
        try Task.checkCancellation()
        Self.activeDiscoveryOrigins[run.runID] = origin
        route.contextBuilderRuns[run.runID] = run
    }

    private func unregisterDiscoveryRun(runID: UUID) {
        Self.activeDiscoveryOrigins.removeValue(forKey: runID)
        route.contextBuilderRuns.removeValue(forKey: runID)
        scope.noteSettlementChanged()
    }

    func commitDiscoveryContext(
        runID: UUID,
        selection: StoredSelection,
        prompt: String,
        clearsPromptOverride: Bool,
        isCurrentOnMain: @escaping @Sendable () async -> Bool
    ) async throws -> (revision: UInt64, savedRevision: UInt64) {
        guard let origin = Self.activeDiscoveryOrigins[runID],
              let activation = workspaceActivation
        else { throw MCPFileToolAuthorityFailure.superseded }
        let current = try await origin.currentWorkspace()
        guard origin.contextRevision(in: current) == origin.contextRevision(in: origin.lease.snapshot),
              let before = activation.executionTab(in: current, command: origin.command),
              before.selection == origin.tab.selection, before.promptText == origin.tab.promptText
        else { throw MCPFileToolAuthorityFailure.superseded }
        let receipt = try await activation.commitHostContext(
            selection: selection,
            previous: before.selection,
            prompt: prompt,
            clearsPromptOverride: clearsPromptOverride,
            expectedSavedRevision: origin.savedContextRevision,
            in: current,
            command: origin.command,
            connectionID: origin.connection.connectionID,
            validatesOrigin: {
                guard (try? await origin.requireCurrent()) != nil else { return false }
                return await isCurrentOnMain()
            }
        )
        return (origin.contextRevision(in: receipt ?? current), activation.savedContextRevision)
    }

    func validateDiscoveryCommit(
        runID: UUID,
        exact: Bool,
        committedRevision: UInt64,
        committedSavedRevision: UInt64?,
        expectedSelection: StoredSelection
    ) async throws {
        guard let origin = Self.activeDiscoveryOrigins[runID],
              let activation = workspaceActivation
        else { throw MCPFileToolAuthorityFailure.superseded }
        let snapshot = try await origin.currentWorkspace()
        guard let live = activation.executionTab(in: snapshot, command: origin.command) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let revision = origin.contextRevision(in: snapshot)
        let equal = revision == committedRevision && activation.savedContextRevision == committedSavedRevision
        guard revision >= committedRevision, !exact || equal, !equal || live.selection == expectedSelection else {
            throw MCPFileToolAuthorityFailure.superseded
        }
    }

    func discoveryOracleToolSettlementCallbacks(
        runID: UUID,
        invocationID: UUID,
        isOwnerCurrent: @escaping @Sendable () -> Bool
    ) async -> OracleToolSettlementCallbacks? {
        guard let origin = Self.activeDiscoveryOrigins[runID] else { return nil }
        return scope.execution?.oracleToolSettlementCallbacks(
            session: origin.command.writer.session,
            invocationID: invocationID,
            toolName: MCPWindowToolName.contextBuilder,
            isOwnerCurrent: { isOwnerCurrent() }
        )
    }

    func executeDiscoveryChildTool(
        name: String,
        args: [String: Value],
        invocation: ToolInvocationContext,
        lease: AgentHostWorkspaceResources.Lease
    ) async throws -> Value {
        switch name {
        case MCPWindowToolName.manageSelection:
            return try await executeHostSelection(args: args, invocation: invocation)
        case MCPWindowToolName.git:
            return try await executeHostGit(args, invocation: invocation)
        case MCPWindowToolName.askUser:
            return try await executeHostAskUser(args, invocation: invocation)
        default:
            let resources = await makeHostFileReadResources(lease)
            guard let binding = await MainActor.run(body: { resources.binding(named: name, route: route) }) else {
                throw MCPFileToolAuthorityFailure.unavailable
            }
            return try await binding(args)
        }
    }
}

extension AgentSessionRuntimeHost.HostFileInvocation {
    func copyContext(workspace: WorkspaceModel) async throws -> CapturedSelectionContext {
        try await W25AppHostMainActorBridge.copyContext(
            workspace: workspace, selectedPromptIDs: tab.selectedMetaPromptIDs
        )
    }

    func contextRevision(in snapshot: DomainWorkspaceSnapshot) -> UInt64 {
        snapshot.contexts.first(where: { $0.metadata.identity == connection.context })?.revisions.workingRevision ?? snapshot.revisions.workingRevision
    }
}

@MainActor
final class AppHostContextBuilderRun: HostContextBuilderRun, MCPDiscoveryRegistration {
    struct OriginDescriptor: Sendable {
        let host: AgentSessionRuntimeHost
        let hostObjectID: ObjectIdentifier
        let route: MCPHostRouteResources
        let tab: ComposeTabState
        let files: WorkspaceFileContextStore
        let lookup: WorkspaceLookupContext
        let connection: MCPHostRouteResources.FileReadConnection
        let commandIdentity: AgentSessionRuntimeStore.WriterIdentity
        let lease: AgentHostWorkspaceResources.Lease
        let sessionObjectID: ObjectIdentifier
        let runID: UUID
        let requireCurrent: @Sendable () async throws -> Void
    }

    nonisolated let host: AgentSessionRuntimeHost
    nonisolated let hostObjectID: ObjectIdentifier
    nonisolated let originRoute: MCPHostRouteResources
    nonisolated let originConnection: MCPHostRouteResources.FileReadConnection
    nonisolated let originCommandIdentity: AgentSessionRuntimeStore.WriterIdentity
    nonisolated let originLease: AgentHostWorkspaceResources.Lease
    nonisolated let originLookup: WorkspaceLookupContext
    nonisolated let originSessionObjectID: ObjectIdentifier
    nonisolated let originRunID: UUID
    nonisolated let originRequireCurrent: @Sendable () async throws -> Void
    private nonisolated let admissionMirror = W25DiscoveryAdmissionMirror()
    private nonisolated let registeredRunIDLock: OSAllocatedUnfairLock<UUID>

    nonisolated var runID: UUID {
        registeredRunIDLock.withLock { $0 }
    }

    var workspaceContext: ContextBuilderWorkspaceContext {
        didSet { reviewGitContext = workspaceContext.reviewGitContext }
    }

    private var committedRevision: UInt64?
    private var committedSavedRevision: UInt64?

    init(
        copyContext: CapturedSelectionContext,
        descriptor: OriginDescriptor,
        workspaceContext: ContextBuilderWorkspaceContext,
        authority: ContextBuilderResolvedRunAuthority
    ) {
        host = descriptor.host
        hostObjectID = descriptor.hostObjectID
        originRoute = descriptor.route
        originConnection = descriptor.connection
        originCommandIdentity = descriptor.commandIdentity
        originLease = descriptor.lease
        originLookup = descriptor.lookup
        originSessionObjectID = descriptor.sessionObjectID
        originRunID = descriptor.runID
        originRequireCurrent = descriptor.requireCurrent
        self.workspaceContext = workspaceContext
        registeredRunIDLock = OSAllocatedUnfairLock(initialState: UUID())
        let lease = descriptor.lease
        let route = descriptor.route
        let connection = descriptor.connection
        let requireCurrent = descriptor.requireCurrent
        super.init(
            copyContext: copyContext,
            route: route,
            tab: descriptor.tab,
            files: descriptor.files,
            lookup: descriptor.lookup,
            parentConnectionID: connection.connectionID,
            originIsCurrent: { lease.rootsAreCurrent && route.fileReadConnectionIsCurrent(connection) },
            requireCurrent: { try await requireCurrent() },
            reviewGitContext: workspaceContext.reviewGitContext,
            restrictsGit: workspaceContext.reviewTargetResolution.restrictsGitToExplicitReadOnly,
            authority: authority
        )
        registeredRunIDLock.withLock { $0 = id }
    }

    static func execute(
        request: MCPContextBuilderRequest,
        invocation: ToolInvocationContext,
        workspace: WorkspaceModel,
        identity: WorkspaceSelectionIdentity,
        initial: MCPTabContextSnapshot,
        destination: OracleExportDestination?,
        context: ContextBuilderWorkspaceContext,
        chatSelection: [UUID]?,
        copyContext: CapturedSelectionContext,
        settings: APISettingsViewModel,
        global: GlobalSettingsStore,
        targetIsActive: Bool,
        descriptor: OriginDescriptor,
        register: @escaping @Sendable (AppHostContextBuilderRun) async throws -> Void,
        unregister: @escaping @Sendable (UUID) async -> Void
    ) async throws -> Value {
        let resolver = OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: settings.oracleModelIsAvailable,
            capturePromptConfiguration: { preset, mode in
                try OraclePromptPackaging.configuration(
                    preset: preset, mode: mode, workspace: workspace, chatSelection: chatSelection
                )
            }
        )
        let guidance = global.effectiveAgentModelsProfile(workspaceID: workspace.id).oracleReconciliationGuidance
        await settings.validateCachedContextBuilderProvidersIfNeeded()
        if settings.isContextBuilderProviderValidationComplete {
            try await settings.awaitInitialCLIAvailability()
            try await descriptor.requireCurrent()
        }
        let authority = try await ContextBuilderExecutionService.reportingModelErrors {
            try await ContextBuilderExecutionService.resolveAuthority(
                identity: identity,
                nestedTabContext: initial,
                workspaceContext: context,
                workspace: workspace,
                settingsManager: global,
                validationComplete: settings.isContextBuilderProviderValidationComplete,
                availability: settings.contextBuilderRestorationAvailabilityContext,
                reconciliationGuidance: guidance,
                targetIsActive: targetIsActive,
                responseType: request.responseType?.rawValue,
                oraclePreset: request.oraclePreset,
                resolver: resolver
            )
        }
        try await descriptor.requireCurrent()
        let run = AppHostContextBuilderRun(
            copyContext: copyContext,
            descriptor: descriptor,
            workspaceContext: context,
            authority: authority
        )
        try await register(run)
        let runID = run.runID
        do {
            let reply = try await MCPToolHeartbeat.runProgress(
                connectionID: descriptor.connection.connectionID,
                tool: MCPWindowToolName.contextBuilder,
                stage: "running",
                message: "Context Builder is running...",
                invocation: invocation
            ) {
                try await run.perform(
                    request, destination: destination, contextSource: run.providerContextSource(),
                    callBudget: invocation.budget, makeProvider: run.discoveryProvider, commitCarrier: run.commitCarrier,
                    validateCommit: { exact in try await run.validateCommit(exact: exact) }
                ) { execution, mode, prompt in
                    try await run.generate(
                        execution: execution, mode: mode, prompt: prompt,
                        workspace: workspace, resolver: resolver, settings: settings, invocation: invocation
                    )
                }
            }
            run.admissionMirror.markClosed()
            await unregister(runID)
            return reply
        } catch {
            run.admissionMirror.markClosed()
            await unregister(runID)
            throw error
        }
    }

    override func didCommit(connectionID: UUID, receipt: MCPRunRoutingCleanupReceipt) {
        super.didCommit(connectionID: connectionID, receipt: receipt)
        admissionMirror.sync(
            admittedConnectionID: admittedConnectionID,
            detachedConnectionID: detachedConnectionID,
            closedDiscovery: closedDiscovery
        )
    }

    override func detach(
        connectionID: UUID,
        close: MCPConnectionCloseContext,
        delivery: MCPResponseDeliverySnapshot?
    ) -> Bool {
        let detached = super.detach(connectionID: connectionID, close: close, delivery: delivery)
        admissionMirror.sync(
            admittedConnectionID: admittedConnectionID,
            detachedConnectionID: detachedConnectionID,
            closedDiscovery: closedDiscovery
        )
        return detached
    }

    func accepts(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool {
        let id = runID
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: originCommandIdentity.sessionID
        ) else { return false }
        return !Task.isCancelled
            && originRoute.contextBuilderRuns[id] === self
            && admissionMirror.admits(connection.connectionID)
            && originRoute.runRouteBindings.connectionIDByRunID[id] == connection.connectionID
            && originLease.rootsAreCurrent
            && originRoute.fileReadConnectionIsCurrent(originConnection)
            && !writer.scope.isRetiring
            && writer.session.tabID == originConnection.tab.tabID
            && writer.identity == originCommandIdentity
            && connection.writerAtBinding == originCommandIdentity
    }

    func blocksSettlement(of owner: ObjectIdentifier) -> Bool {
        originSessionObjectID == owner
    }

    func validatedLookup() async throws -> WorkspaceLookupContext {
        try await originRequireCurrent()
        return originLookup
    }

    func providerContextSource() -> MCPHostRouteResources.ProviderContextSource {
        providerContextSource { [unowned self] in
            var snapshot = workspaceContext.nestedDiscoveryTabContext(runID: id)
            snapshot.savedCarrierSessionID = originConnection.savedCarrierSessionID
            snapshot.runAttemptIDAtBinding = originConnection.runAttemptIDAtBinding
            snapshot.modelWriterAtBinding = .captured(originCommandIdentity)
            return snapshot
        }
    }

    func validateGitArtifactSelection(
        target: ContextBuilderReviewTarget,
        selection: StoredSelection,
        workspaceID: UUID,
        tabID: UUID,
        selectionRevision: UInt64,
        store: WorkspaceFileContextStore,
        requireCurrent: @escaping @Sendable () async throws -> Void
    ) async throws {
        guard workspaceContext.reviewTargetResolution == .available(target) else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        _ = try await workspaceContext.authorizeFinalReviewSelection(
            selection, workspaceID: workspaceID, tabID: tabID, selectionRevision: selectionRevision, store: store
        )
        try await requireCurrent()
        guard tab.selection == selection else { throw MCPFileToolAuthorityFailure.superseded }
    }

    func commitStagedSelection(
        _ selection: StoredSelection,
        replacing previous: StoredSelection,
        connectionID: UUID
    ) throws {
        guard accepts(connectionID), tab.selection == previous else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        tab.selection = selection
    }

    func commitCarrier() async throws {
        admissionMirror.markClosed()
        guard committedRevision == nil else { throw MCPFileToolAuthorityFailure.superseded }
        let (revision, savedRevision) = try await host.commitDiscoveryContext(
            runID: runID,
            selection: tab.selection,
            prompt: tab.promptText,
            clearsPromptOverride: usedOutput,
            isCurrentOnMain: { [weak self] in
                await W25AppHostMainActorBridge.discoveryIsCurrent(self)
            }
        )
        committedRevision = revision
        committedSavedRevision = savedRevision
    }

    func validateCommit(exact: Bool) async throws {
        guard current, let committedRevision else { throw MCPFileToolAuthorityFailure.superseded }
        try await host.validateDiscoveryCommit(
            runID: runID,
            exact: exact,
            committedRevision: committedRevision,
            committedSavedRevision: committedSavedRevision,
            expectedSelection: tab.selection
        )
    }

    func discoveryProvider(
        _ receipt: MCPRunRoutingCleanupReceipt,
        replacement: @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt
    ) -> HeadlessAgentProvider {
        #if DEBUG
            if let factory = host.discoveryProviderForTesting {
                return factory(authority, receipt) { [weak self] in
                    let next = try await replacement()
                    self?.admissionMirror.resetConnectionForReplacement()
                    return next
                }
            }
        #endif
        return makeProvider(receipt) { [weak self] in
            let next = try await replacement()
            self?.admissionMirror.resetConnectionForReplacement()
            return next
        }
    }

    func generate(
        execution: ResolvedOracleExecution,
        mode: HeadlessMode,
        prompt: String,
        workspace: WorkspaceModel,
        resolver: OracleExecutionResolver,
        settings: APISettingsViewModel,
        invocation: ToolInvocationContext
    ) async throws -> ChatSendReply {
        let exact = mode == .review
        try await validateCommit(exact: exact)
        guard let committedRevision else { throw MCPFileToolAuthorityFailure.superseded }
        try execution.validateAvailability(using: settings.oracleModelIsAvailable)
        let finalAuthorization = try await exact ? workspaceContext.authorizeFinalReviewSelection(
            tab.selection,
            workspaceID: workspace.id,
            tabID: tab.id,
            selectionRevision: committedRevision,
            store: files
        ) : nil
        let runID = self.runID
        let lease = originLease
        let connection = originConnection
        let route = originRoute
        let toolSettlement = await host.discoveryOracleToolSettlementCallbacks(
            runID: runID,
            invocationID: invocation.invocationID,
            isOwnerCurrent: { [weak self] in
                guard let self else { return false }
                return !Task.isCancelled
                    && route.contextBuilderRuns[runID] === self
                    && lease.rootsAreCurrent
                    && route.fileReadConnectionIsCurrent(connection)
            }
        )
        return try await answer(
            execution, mode: mode, prompt: prompt,
            history: OracleConversationHistory(
                workspace: workspace,
                data: ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory),
                tabID: tab.id,
                sessionID: originCommandIdentity.sessionID,
                runID: originRunID
            ),
            resolver: resolver, runtime: OracleHeadlessRuntime(aiQueriesService: settings.aiQueriesService),
            selectionRevision: committedRevision, finalReviewAuthorization: finalAuthorization,
            toolSettlement: toolSettlement,
            requireCommit: { try await self.validateCommit(exact: exact) }
        )
    }

    func execute(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await executeDiscoveryTool(name: name, args: args, invocation: invocation) {
            try await host.executeDiscoveryChildTool(name: name, args: args, invocation: invocation, lease: originLease)
        }
    }
}
