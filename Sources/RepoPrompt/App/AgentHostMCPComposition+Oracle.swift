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
    func executeHostOracle(name: String, args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let ticket: OracleHistoryAdmission.Ticket? = if name == MCPWindowToolName.askOracle, try OracleBackgroundContract.operation(args, read: false) == "send",
                                                        let workspaceID = workspaceActivation?.key.owner.workspaceID
        {
            try await W25AppHostMainActorBridge.captureOracleHistoryAdmission(workspaceID: workspaceID)
        } else { nil }
        let origin = try await captureHostFileInvocation(invocation)
        guard let settings = workspaceActivation?.providerSettings,
              let runID = origin.connection.runID,
              await ServerNetworkManager.shared.runPurpose(for: origin.connection.connectionID) == .agentModeRun
        else { throw MCPFileToolAuthorityFailure.unavailable }
        if let explicit = args["_tabID"], explicit.stringValue.flatMap(UUID.init(uuidString:)) != origin.tab.id {
            throw MCPError.invalidParams("Oracle requires the tab bound to the originating Agent connection")
        }
        let workspace = try WorkspaceModel.sessionWorkspace(from: origin.lease.snapshot.document)
        let session = origin.command.writer.session
        let attemptID = session.activeRunAttemptID
        let history = OracleConversationHistory(
            workspace: workspace,
            data: ChatDataService(workspaceStorageDirectory: route.workspaceStorageDirectory),
            tabID: origin.tab.id,
            sessionID: origin.command.identity.sessionID,
            runID: runID
        )
        let control = await W25AppHostMainActorBridge.backgroundControl(for: history)
        let caller: OracleBackgroundCaller? = session.persistentSessionBindingIdentity.map { binding in
            .init(
                session: session,
                owner: .init(workspaceID: workspace.id, binding: binding),
                runID: runID,
                bindingTransitionGeneration: session.bindingTransitionGeneration,
                stopFence: .init(session: session), settled: { [weak scope] in
                    scope?.linkExecution?.agentSessionLinkReconcileOracleWake(session)
                    scope?.noteSettlementChanged()
                    Task { await W25AppHostMainActorBridge.schedulePreparedOversightCleanup() }
                }
            ) { [weak self] in
                !MCPRoutingInventory.shared.snapshot.isTerminating
                    && !session.bindingTransitionInProgress && !session.worktreeBindingTransitionInProgress
                    && !session.isChangingExecutionLocation
                    && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: binding.sessionID)
                    && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: binding.sessionID)
                    && session.persistentSessionBindingIdentity == binding
                    && self?.hostFileCommand(origin.connection)?.identity == origin.command.identity
                    && origin.lease.rootsAreCurrent
            }
        }
        try await origin.requireCurrent()
        if name == MCPWindowToolName.oracleChatLog {
            let result: Value
            if try OracleBackgroundContract.operation(args, read: true) == "collect" {
                result = try await control.collectBackground(args: args, caller: caller, requireCurrent: origin.requireCurrent)
            } else {
                var logArgs = args
                logArgs.removeValue(forKey: "op")
                try MCPOracleToolService.validateChatLog(logArgs)
                result = try await .object(W25AppHostMainActorBridge.readOracleLog(
                    history: history,
                    args: logArgs,
                    revalidate: origin.requireCurrent
                ))
            }
            try await origin.requireCurrent()
            return result
        }

        let chatSelection: [UUID]? = if let chatID = origin.tab.activeChatSessionID, try OracleBackgroundContract.operation(args, read: false) == "send" {
            try await history.data.activeOraclePromptSelection(chatID: chatID, tabID: origin.tab.id, workspace: workspace)
        } else {
            nil
        }
        let call = OracleBackgroundInvocationRegistry.AttachedCall { session.inputArrived(runID: runID, attemptID: attemptID) }
        let requireWorker: @Sendable () async throws -> Void = {
            try await call.authorize(asCall: origin.requireCurrent, asBackground: { _ = try await origin.requireRetainedWorkspace() })
        }
        let executionAdapter = await HostOracleExecutionAdapter.make(
            workspace: workspace,
            chatSelection: chatSelection,
            settings: settings,
            history: history,
            files: origin.lease.resources.files,
            requireCurrent: origin.requireCurrent,
            requireRetained: requireWorker
        )
        let routeID = routeID
        let export = GeneratedOracleExportFileWriter.exporter(store: origin.lease.resources.files, check: origin.requireCurrent)
        let tool = await MainActor.run {
            MCPAgentOracleTool(
                capture: { [self] request in
                    try await settings.awaitInitialCLIAvailability()
                    try await origin.requireCurrent()
                    var context = try await captureHostOracleContext(origin: origin, workspace: workspace, runID: runID, mode: request.mode, requests: request.attachments, invocation: request.invocation)
                    context.historyTicket = ticket
                    let destination = try request.exportResponse ? GeneratedOracleExportFileWriter.makeOracleExportDestination(
                        workspaceID: workspace.id, repoPaths: origin.lease.snapshot.document.metadata.canonicalLoadableRepoPaths, windowID: routeID, tabID: origin.tab.id, lookupContext: origin.lookup
                    ) : nil
                    return (context, destination)
                },
                sendChat: { try await executionAdapter.send($0, context: $1) },
                unsupportedBackground: { OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: $0) },
                backgroundCaller: { _, _, _ in caller }, admitsStart: { await $0.admitsStart() },
                backgroundControl: { args, _, cancel in
                    try await control.executeBackgroundOracleControl(args: args, caller: caller, cancel: cancel)
                },
                startBackground: { args, context, caller, id, publicationHandoff, exporting in
                    try await control.start(args: args, caller: caller, invocationID: id, publicationHandoff: publicationHandoff, exporting: exporting, prepare: { try await executionAdapter.prepareBackground(args, context: context) })
                },
                sendAttached: { args, context, caller, id, exporting, direct in
                    try await control.sendAttached(args: args, caller: caller, invocationID: id, call: call, exporting: exporting, prepare: { try await executionAdapter.prepareBackground(args, context: context) }, direct: direct)
                },
                busyContinuation: control.backgroundBusyContinuation,
                busyAfterClaim: control.backgroundBusyAfterClaim,
                sendStageProgress: { connection, tool, stage, message in
                    guard let connection else { return }
                    await ServerNetworkManager.shared.sendProgress(for: connection, tool: tool, kind: .stage, stage: stage, message: message)
                },
                withHeartbeat: { connection, tool, stage, message, operation in
                    try await MCPToolHeartbeat.runProgress(connectionID: connection, tool: tool, stage: stage, message: message, invocation: invocation, operation: operation)
                },
                export: export,
                exportRetained: GeneratedOracleExportFileWriter.exporter(store: origin.lease.resources.files, check: requireWorker)
            )
        }
        let result = try await tool.executeAskOracle(args: args, invocationContext: invocation)
        try await origin.requireCurrent()
        return result
    }

    private func captureHostOracleContext(
        origin: HostFileInvocation,
        workspace: WorkspaceModel,
        runID: UUID,
        mode: String,
        requests: [OracleAttachmentRequest],
        invocation: ToolInvocationContext
    ) async throws -> OracleSendTabContext {
        let tab = origin.tab
        let sessionID = origin.command.identity.sessionID
        let session = origin.command.writer.session
        let source: OracleSendPackagingContext
        if mode == "review", let delegated = try scope.mcp.mcpDelegatedAgentRunOracleReviewContext(
            tabID: tab.id, workspaceID: workspace.id, sessionID: sessionID, runID: runID
        ) {
            source = try .init(delegated: delegated)
        } else {
            let snapshot = try await origin.freezeOracleReviewSource(workspace: workspace, storageDirectory: route.workspaceStorageDirectory)
            source = .init(
                sourceTabID: snapshot.sourceTabID,
                sourceWorkspaceID: snapshot.workspaceID,
                sourceSelectionRevision: snapshot.sourceSelectionRevision,
                sourceAgentSessionID: snapshot.sourceAgentSessionID,
                sourceAgentRunID: snapshot.sourceAgentRunID,
                promptText: snapshot.promptText,
                selection: snapshot.selection,
                lookupContext: snapshot.lookupContext,
                reviewGitContext: snapshot.reviewGitContext,
                provenance: .direct
            )
        }
        var paths: [String] = []
        if !requests.isEmpty, let configuration = scope.attachments.configuration, let location = configuration.location(session),
           await configuration.locationIsCurrent(location, session)
        {
            paths = Self.hostOracleAuthorizedAttachmentPaths(session: session, agentSessionID: sessionID, location: location)
        }
        let attachments = try await MCPOracleToolService.loadOracleImages(requests, store: origin.lease.resources.files, lookupContext: origin.lookup, sessionAttachmentPaths: paths)
        try await origin.requireCurrent()
        var context = OracleSendTabContext(
            tabID: tab.id,
            workspaceID: workspace.id,
            origin: .askOracle,
            agentModeSessionID: sessionID,
            agentModeRunID: runID,
            activationPolicy: .background,
            packaging: source,
            attachments: attachments
        )
        context.toolSettlement = scope.execution?.oracleToolSettlementCallbacks(session: session, invocationID: invocation.invocationID, toolName: MCPWindowToolName.askOracle, isOwnerCurrent: {
            origin.command.isCurrent
        })
        context.worktreeScopeIsCurrent = W25AppHostMainActorBridge.wrapMainActorAsyncBool(origin.worktreeScopeIsCurrent)
        return context
    }

    private static func hostOracleAuthorizedAttachmentPaths(
        session: AgentTabSession,
        agentSessionID: UUID,
        location: AgentSessionAttachmentLocation
    ) -> [String] {
        let storagePrefix = AgentAttachmentStore.managedStorageRootURL(for: location.workspaceDirectory).path + "/"
        let retainedStore = location.retainedRoot.map { AgentSessionAttachmentStore(rootURL: $0) }
        var candidates: [AgentFileAttachment] = []
        switch session.attachmentTurnState {
        case .idle:
            break
        case let .reserved(_, attachments), let .consumed(_, attachments):
            candidates.append(contentsOf: attachments)
        }
        candidates.append(contentsOf: session.attachmentsPendingProviderConsumptionCleanup)
        for item in session.items where item.kind == .user {
            candidates.append(contentsOf: item.attachments)
        }
        var seen: Set<String> = []
        var paths: [String] = []
        for attachment in candidates {
            guard case let .localFile(path) = attachment.source else { continue }
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            let isManagedTemporaryFile = standardized.hasPrefix(storagePrefix)
                && !standardized.dropFirst(storagePrefix.count).contains("/")
            let isRetainedSessionFile = retainedStore?.isRetainedPath(standardized, sessionID: agentSessionID) == true
            guard isManagedTemporaryFile || isRetainedSessionFile,
                  seen.insert(standardized).inserted
            else { continue }
            paths.append(standardized)
        }
        return paths
    }
}

extension AgentSessionRuntimeHost.HostFileInvocation {
    func freezeOracleReviewSource(workspace: WorkspaceModel, storageDirectory: URL) async throws -> AgentRunOracleReviewSource.Captured {
        let directory = WorkspaceSessionSidecarMigration.workspaceDirectory(for: workspace, root: storageDirectory)
        let sessionID = command.identity.sessionID
        let bindings = connection.lookupSource.worktreeBindings
        let gitContext = await FrozenPromptGitReviewContext.make(
            workspaceID: workspace.id,
            workspaceDirectoryPath: directory.path,
            workspaceRootPaths: workspace.repoPaths,
            tabID: tab.id,
            sessionID: sessionID,
            bindings: bindings,
            base: "HEAD",
            selectedRootPath: workspace.repoPaths.first,
            store: lease.resources.files
        )
        try await requireCurrent()
        return .init(
            sourceTabID: tab.id,
            workspaceID: workspace.id,
            sourceSelectionRevision: lease.snapshot.contexts.first(where: { $0.metadata.identity.contextID == tab.id })?.revisions.workingRevision ?? lease.snapshot.revisions.workingRevision,
            promptText: tab.promptText,
            selection: tab.selection,
            lookupContext: lookup,
            reviewGitContext: gitContext,
            sourceAgentSessionID: sessionID,
            sourceAgentRunID: connection.runID,
            sourceWorktreeBindings: bindings
        )
    }
}

@AgentSessionActor
extension OracleBackgroundCaller {
    init(
        session: AgentTabSession,
        owner: OracleBackgroundInvocationRegistry.Owner,
        runID: UUID,
        bindingTransitionGeneration: UInt64,
        stopFence: AgentRunStartStopFence,
        settled: @escaping @AgentSessionActor @Sendable () -> Void = {},
        validate: @escaping @AgentSessionActor @Sendable () -> Bool
    ) {
        let attempt = session.activeRunAttemptID
        let current: @AgentSessionActor @Sendable () -> Bool = {
            validate() && session.runID == runID && session.activeRunAttemptID == attempt && stopFence.permitsStart(of: session)
        }
        self.init(owner: owner, runID: runID, validate: current, bindingIsCurrent: validate, admitsStart: {
            current() && session.bindingTransitionGeneration == bindingTransitionGeneration && session.runState.isActive
        }, installStopOwner: {
            session.installOracleBackgroundOwnerIfDrained(owner)
        }, settled: settled)
    }
}
