import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

extension AgentSessionRuntimeHost {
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
        let resolver = OracleExecutionResolver(
            resolveModel: AIModel.fromModelName,
            isModelAvailable: settings.oracleModelIsAvailable,
            capturePromptConfiguration: { preset, mode in try OraclePromptPackaging.configuration(preset: preset, mode: mode, workspace: workspace, chatSelection: chatSelection) }
        )
        let global = modelRouterSettingsStore
        let guidance = global.effectiveAgentModelsProfile(workspaceID: workspace.id).oracleReconciliationGuidance
        await settings.validateCachedContextBuilderProvidersIfNeeded()
        if settings.isContextBuilderProviderValidationComplete {
            try await settings.awaitInitialCLIAvailability()
            try await origin.requireCurrent()
        }
        let authority = try await ContextBuilderExecutionService.reportingModelErrors {
            try await ContextBuilderExecutionService.resolveAuthority(
                identity: identity,
                nestedTabContext: initial,
                workspaceContext: context,
                workspace: workspace,
                settingsManager: global,
                validationComplete: settings.isContextBuilderProviderValidationComplete, availability: settings.contextBuilderRestorationAvailabilityContext,
                reconciliationGuidance: guidance,
                targetIsActive: scope.installedInteractions != nil,
                responseType: request.responseType?.rawValue,
                oraclePreset: request.oraclePreset,
                resolver: resolver
            )
        }
        try await origin.requireCurrent()
        guard !route.contextBuilderRuns.values.contains(where: { $0.blocksSettlement(of: ObjectIdentifier(origin.command.writer.session)) }) else {
            throw MCPError.invalidRequest("Context Builder is already running for this Agent session")
        }
        // Switching the feature off cancels this task, which validation above may not have noticed.
        try Task.checkCancellation()
        let run = try AppHostContextBuilderRun(copyContext: origin.copyContext(workspace: workspace), host: self, origin: origin, workspaceContext: context, authority: authority)
        route.contextBuilderRuns[run.id] = run
        defer {
            route.contextBuilderRuns.removeValue(forKey: run.id)
            scope.noteSettlementChanged()
        }
        return try await MCPToolHeartbeat.runProgress(
            connectionID: parent.connectionID,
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
                try await run.generate(execution: execution, mode: mode, prompt: prompt, workspace: workspace, resolver: resolver, settings: settings, invocation: invocation)
            }
        }
    }
}

extension AgentSessionRuntimeHost.HostFileInvocation {
    func copyContext(workspace: WorkspaceModel) throws -> CapturedSelectionContext {
        try .init(
            workspaceID: workspace.id,
            preset: workspace.copyPresetId.flatMap(CopyPresetManager.shared.preset(with:)) ?? BuiltInCopyPresets.standard,
            customizations: workspace.copyCustomizations,
            selectedPromptIDs: tab.selectedMetaPromptIDs,
            settings: .shared
        )
    }

    func contextRevision(in snapshot: DomainWorkspaceSnapshot) -> UInt64 {
        snapshot.contexts.first(where: { $0.metadata.identity == connection.context })?.revisions.workingRevision ?? snapshot.revisions.workingRevision
    }
}

@MainActor
final class AppHostContextBuilderRun: HostContextBuilderRun, MCPDiscoveryRegistration {
    let host: AgentSessionRuntimeHost
    let origin: AgentSessionRuntimeHost.HostFileInvocation
    var workspaceContext: ContextBuilderWorkspaceContext {
        didSet { reviewGitContext = workspaceContext.reviewGitContext }
    }

    private var committedRevision: UInt64?
    private var committedSavedRevision: UInt64?

    init(copyContext: CapturedSelectionContext, host: AgentSessionRuntimeHost, origin: AgentSessionRuntimeHost.HostFileInvocation, workspaceContext: ContextBuilderWorkspaceContext, authority: ContextBuilderResolvedRunAuthority) {
        self.host = host
        self.origin = origin
        self.workspaceContext = workspaceContext
        super.init(
            copyContext: copyContext,
            route: host.route,
            tab: origin.tab,
            files: origin.lease.resources.files,
            lookup: origin.lookup,
            parentConnectionID: origin.connection.connectionID,
            originIsCurrent: { origin.lease.rootsAreCurrent && host.hostFileCommand(origin.connection)?.identity == origin.command.identity },
            requireCurrent: origin.requireCurrent,
            reviewGitContext: workspaceContext.reviewGitContext,
            restrictsGit: workspaceContext.reviewTargetResolution.restrictsGitToExplicitReadOnly,
            authority: authority
        )
    }

    func accepts(_ connection: MCPHostRouteResources.FileReadConnection) -> Bool {
        admits(connection.connectionID) && connection.writerAtBinding == origin.command.identity
    }

    func blocksSettlement(of owner: ObjectIdentifier) -> Bool {
        ObjectIdentifier(origin.command.writer.session) == owner
    }

    func validatedLookup() async throws -> WorkspaceLookupContext {
        try await origin.requireCurrent()
        return origin.lookup
    }

    func providerContextSource() -> MCPHostRouteResources.ProviderContextSource {
        providerContextSource { [unowned self] in
            var snapshot = workspaceContext.nestedDiscoveryTabContext(runID: id)
            snapshot.savedCarrierSessionID = origin.connection.savedCarrierSessionID
            snapshot.runAttemptIDAtBinding = origin.connection.runAttemptIDAtBinding
            snapshot.modelWriterAtBinding = .captured(origin.command.identity)
            return snapshot
        }
    }

    func fileInvocation(_ invocation: ToolInvocationContext) async throws -> AgentSessionRuntimeHost.HostFileInvocation {
        let connection = try route.fileReadConnection(metadata: invocation.metadata)
        let validate: @MainActor @Sendable () async throws -> DomainWorkspaceSnapshot = { [self] in
            let snapshot = try await origin.currentWorkspace()
            guard await ServerNetworkManager.shared.validateToolInvocationContext(invocation, expectedWindowID: route.identity.routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)),
                  accepts(connection.connectionID), route.fileReadConnectionIsCurrent(connection) else { throw MCPFileToolAuthorityFailure.superseded }
            return snapshot
        }
        let snapshot = try await validate()
        let lease = try await origin.lease.capture(workspaceID: connection.context.workspaceID, authority: .canonical) { $0 == snapshot }
        return .init(
            lease: lease,
            tab: tab,
            lookup: origin.lookup,
            command: origin.command,
            connection: connection, discovery: self,
            requireRetainedWorkspace: validate,
            selectionCommit: .init(),
            currentWorkspace: validate
        )
    }

    func commitCarrier() async throws {
        let current = try await origin.currentWorkspace()
        guard let activation = host.workspaceActivation, committedRevision == nil,
              origin.contextRevision(in: current) == origin.contextRevision(in: origin.lease.snapshot),
              let before = activation.executionTab(in: current, command: origin.command),
              before.selection == origin.tab.selection, before.promptText == origin.tab.promptText else { throw MCPFileToolAuthorityFailure.superseded }
        let receipt = try await activation.commitHostContext(
            selection: tab.selection,
            previous: before.selection,
            prompt: tab.promptText,
            clearsPromptOverride: usedOutput, expectedSavedRevision: origin.savedContextRevision,
            in: current,
            command: origin.command,
            connectionID: origin.connection.connectionID,
            validatesOrigin: {
                await (try? self.origin.requireCurrent()) != nil && self.current
            }
        )
        committedRevision = origin.contextRevision(in: receipt ?? current)
        committedSavedRevision = activation.savedContextRevision
    }

    func validateCommit(exact: Bool) async throws {
        let snapshot = try await origin.currentWorkspace()
        guard current, let committedRevision, let activation = host.workspaceActivation,
              let live = activation.executionTab(in: snapshot, command: origin.command) else { throw MCPFileToolAuthorityFailure.superseded }
        let revision = origin.contextRevision(in: snapshot)
        let equal = revision == committedRevision && activation.savedContextRevision == committedSavedRevision
        guard revision >= committedRevision, !exact || equal, !equal || live.selection == tab.selection else { throw MCPFileToolAuthorityFailure.superseded }
    }

    func discoveryProvider(_ receipt: MCPRunRoutingCleanupReceipt, replacement: @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt) -> HeadlessAgentProvider {
        #if DEBUG
            if let factory = host.discoveryProviderForTesting { return factory(authority, receipt, replacement) }
        #endif
        return makeProvider(receipt, replacement: replacement)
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
        guard let committedRevision, let runID = origin.connection.runID else { throw MCPFileToolAuthorityFailure.superseded }
        try execution.validateAvailability(using: settings.oracleModelIsAvailable)
        let finalAuthorization = try await exact ? workspaceContext.authorizeFinalReviewSelection(
            tab.selection,
            workspaceID: workspace.id,
            tabID: tab.id,
            selectionRevision: committedRevision,
            store: files
        ) : nil
        return try await answer(
            execution, mode: mode, prompt: prompt,
            history: OracleConversationHistory(
                workspace: workspace,
                data: ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory),
                tabID: tab.id,
                sessionID: origin.command.identity.sessionID,
                runID: runID
            ),
            resolver: resolver, runtime: OracleHeadlessRuntime(aiQueriesService: settings.aiQueriesService),
            selectionRevision: committedRevision, finalReviewAuthorization: finalAuthorization,
            toolSettlement: host.scope.execution?.oracleToolSettlementCallbacks(
                session: origin.command.writer.session,
                invocationID: invocation.invocationID,
                toolName: MCPWindowToolName.contextBuilder,
                isOwnerCurrent: { self.current }
            ),
            requireCommit: { try await self.validateCommit(exact: exact) }
        )
    }

    func execute(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await executeDiscoveryTool(name: name, args: args, invocation: invocation) {
            switch name {
            case MCPWindowToolName.manageSelection:
                return try await host.executeHostSelection(args: args, invocation: invocation)
            case MCPWindowToolName.git:
                return try await host.executeHostGit(args, invocation: invocation)
            case MCPWindowToolName.askUser:
                return try await host.executeHostAskUser(args, invocation: invocation)
            default:
                guard let binding = host.makeHostFileReadResources(origin.lease).binding(named: name, route: route) else { throw MCPFileToolAuthorityFailure.unavailable }
                return try await binding(args)
            }
        }
    }
}

#if DEBUG
    extension AgentSessionRuntimeHost {
        typealias DiscoveryProviderFactory = (ContextBuilderResolvedRunAuthority, MCPRunRoutingCleanupReceipt, @escaping @MainActor @Sendable () async throws -> MCPRunRoutingCleanupReceipt) -> HeadlessAgentProvider
        private static var discoveryFactories: [ObjectIdentifier: DiscoveryProviderFactory] = [:]
        var discoveryProviderForTesting: DiscoveryProviderFactory? {
            get { Self.discoveryFactories[ObjectIdentifier(self)] }
            set { Self.discoveryFactories[ObjectIdentifier(self)] = newValue }
        }
    }
#endif
