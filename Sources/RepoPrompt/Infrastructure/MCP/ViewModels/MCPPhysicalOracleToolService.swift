import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext

@MainActor
struct MCPPhysicalOracleToolService {
    typealias RequestMetadata = MCPRequestMetadata
    typealias ResolvedTabContextSnapshot = MCPResolvedTabContextSnapshot
    typealias TabContextSnapshot = MCPTabContextSnapshot
    typealias SendChat = @MainActor @Sendable (
        _ args: [String: Value],
        _ promptVM: PromptViewModel,
        _ tabContext: OracleSendTabContext?
    ) async throws -> [String: Value]
    typealias StabilizedVirtualContext = @MainActor @Sendable (
        _ context: TabContextSnapshot
    ) async -> TabContextSnapshot
    typealias ResolveDelegatedReviewPackaging = @MainActor @Sendable (
        _ conversationTabID: UUID,
        _ conversationWorkspaceID: UUID?,
        _ conversationAgentSessionID: UUID?,
        _ conversationAgentRunID: UUID?
    ) async throws -> OracleSendPackagingContext?

    let askOracleToolName: String
    let oracleSendToolName: String
    let oracleChatLogToolName: String
    let promptVM: PromptViewModel
    let oracleVM: OracleViewModel
    let liveRunPurpose: MCPAppPhysicalCapabilityAdapters.LiveRunPurpose
    let resolveTabContextSnapshot: (RequestMetadata) throws -> ResolvedTabContextSnapshot
    let requireCurrentTabContext: (String) async throws -> TabContextSnapshot
    let stabilizedVirtualContext: StabilizedVirtualContext
    let resolveDelegatedReviewPackaging: ResolveDelegatedReviewPackaging
    let rebindChatSessionIfNeeded: (_ metadata: RequestMetadata, _ chatIDString: String) throws -> Void
    let resolveTabIDForAgentMode: (_ args: [String: Value], _ connectionID: UUID?) async throws -> UUID
    let requireTargetWindow: () throws -> WindowState
    let rawExplicitTabID: (_ args: [String: Value]) -> String?
    let sendStageProgress: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String) async -> Void
    let withHeartbeat: (_ connectionID: UUID?, _ tool: String, _ stage: String, _ message: String, _ operation: @escaping MCPOracleToolService.ChatSendOperation) async throws -> [String: Value]
    let sendChat: SendChat
    let exportOracleResponse: MCPOracleToolService.ExportOracleResponse
    var requireLiveReply: @MainActor @Sendable () async throws -> Void = {}

    func executeOracleUtils(args: [String: Value]) async throws -> Value {
        switch try MCPOracleToolService.parseUtility(args) {
        case .models:
            try await promptVM.apiSettingsViewModel?.awaitInitialCLIAvailability()
            let workspaceID = try requireTargetWindow().workspaceManager.activeWorkspace?.id
            return .string(MCPOracleToolService.modelsText(
                planningModelRaw: promptVM.planningModelName, workspaceID: workspaceID,
                isAvailable: { promptVM.mcpOracleIsProviderConfigured(for: $0) }
            ))
        case let .sessions(request):
            return try await .object(oracleVM.tool_chatList(request))
        }
    }

    func executeOracleChatLog(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        let operation = try OracleBackgroundContract.operation(args, read: true)
        if operation == "collect" { return try await executeBackgroundOracleControl(args: args, invocation: invocationContext, cancel: false) }
        var args = args
        args.removeValue(forKey: "op")
        guard let connectionID = invocationContext.connectionID else {
            throw MCPError.invalidParams("oracle_chat_log requires an active MCP connection")
        }

        try MCPOracleToolService.validateChatLog(args)

        let hasExplicitTabID = rawExplicitTabID(args) != nil
        let tabID: UUID
        let tabContext: TabContextSnapshot?
        if hasExplicitTabID {
            tabID = try await resolveTabIDForAgentMode(args, connectionID)
            let requestContext = try? await requireCurrentTabContext(oracleChatLogToolName)
            tabContext = (requestContext?.tabID == tabID) ? requestContext : nil
        } else {
            let currentContext = try await requireCurrentTabContext(oracleChatLogToolName)
            tabID = currentContext.tabID
            tabContext = currentContext
        }
        let targetWindow = try requireTargetWindow()
        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: tabContext)

        let result = try await oracleVM.tool_oracleChatLog(
            args: args,
            tabID: tabID,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID
        )
        try await requireLiveReply()
        return .object(result)
    }

    // MARK: - ask_oracle (agent-mode only)

    private func captureAskOracle(_ request: MCPAgentOracleCapture, historyTicket: OracleHistoryAdmission.Ticket?) async throws -> (OracleSendTabContext, OracleExportDestination?) {
        let targetWindow = try requireTargetWindow()
        let workspace = targetWindow.workspaceManager.activeWorkspace
        if let historyTicket, workspace?.id != historyTicket.workspaceID { throw MCPFileToolAuthorityFailure.superseded }

        let tabID = try await resolveTabIDForAgentMode(request.arguments, request.connectionID)
        let requestContext = try? await requireCurrentTabContext(askOracleToolName)
        let virtualContext = (requestContext?.tabID == tabID) ? requestContext : nil
        let owner = await resolveAgentOracleOwner(tabID: tabID, targetWindow: targetWindow, tabContext: virtualContext)
        var tabContext: OracleSendTabContext
        if let virtualContext, virtualContext.tabID == tabID {
            tabContext = try await oracleSendTabContext(
                from: virtualContext,
                owner: owner,
                origin: .askOracle,
                mode: request.mode,
                attachmentRequests: request.attachments
            )
        } else {
            guard let tabSnapshot = targetWindow.workspaceManager.composeTabSnapshot(for: tabID) else {
                throw MCPError.internalError("Unable to resolve compose tab context for ask_oracle")
            }
            let lookupContext = try await oraclePackagingLookupContext(owner: owner)
            let scopeCheck = try await captureWindowBoundWorktreeScopeCheck(
                lookupContext: lookupContext,
                owner: owner,
                fallbackBindings: nil,
                workspaceID: workspace?.id,
                tabID: tabID,
                targetWindow: targetWindow
            )
            let attachments = try await loadOracleImages(
                request.attachments,
                lookupContext: lookupContext,
                sessionAttachmentPaths: sessionAttachmentPaths(
                    for: request.attachments,
                    tabID: tabID,
                    owner: owner
                )
            )
            let reviewGitContext = await promptVM.freezePromptGitReviewContext(
                workspaceID: workspace?.id,
                tabID: tabID,
                sessionID: owner.agentSessionID,
                bindings: owner.worktreeBindingState.bindings ?? [],
                base: "HEAD"
            )
            let workspaceID = workspace?.id
            let directPackaging = OracleSendPackagingContext(
                sourceTabID: tabID,
                sourceWorkspaceID: workspaceID,
                sourceSelectionRevision: workspaceID.map {
                    targetWindow.workspaceManager.selectionRevisionForMCP(
                        workspaceID: $0,
                        tabID: tabID
                    )
                } ?? 0,
                sourceAgentSessionID: owner.agentSessionID,
                sourceAgentRunID: owner.runID,
                promptText: tabSnapshot.promptText,
                selection: tabSnapshot.selection,
                lookupContext: lookupContext,
                reviewGitContext: reviewGitContext,
                provenance: .direct
            )
            let packaging = try await reviewPackaging(
                mode: request.mode,
                conversationTabID: tabID,
                conversationWorkspaceID: workspaceID,
                owner: owner,
                direct: directPackaging
            )
            tabContext = OracleSendTabContext(
                tabID: tabID,
                workspaceID: workspaceID,
                origin: .askOracle,
                agentModeSessionID: owner.agentSessionID,
                agentModeRunID: owner.runID,
                packaging: packaging,
                attachments: attachments
            )
            tabContext.worktreeScopeIsCurrent = scopeCheck
        }

        // Both foreground and background sends resolve models after this capture.
        let settings = promptVM.apiSettingsViewModel
        try await settings?.awaitInitialCLIAvailability()
        try Task.checkCancellation()
        if let scopeCheck = tabContext.worktreeScopeIsCurrent, await !scopeCheck() {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        try await requireLiveReply()
        try Task.checkCancellation()
        if let scopeCheck = tabContext.worktreeScopeIsCurrent, await !scopeCheck() {
            throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
        }
        guard (try? requireTargetWindow()) === targetWindow, !targetWindow.isClosing,
              targetWindow.workspaceManager.activeWorkspaceID == workspace?.id,
              tabContext.workspaceID == workspace?.id,
              promptVM.apiSettingsViewModel === settings
        else { throw MCPFileToolAuthorityFailure.superseded }
        if let historyTicket { try OracleHistoryAdmission.shared.require(historyTicket) }

        if let invocationID = request.invocation.metadata.invocationID {
            tabContext.toolSettlement = targetWindow.agentModeViewModel.oracleToolSettlementCallbacks(tabID: tabID, sessionID: owner.agentSessionID, runID: owner.runID, invocationID: invocationID, toolName: askOracleToolName)
        }

        let exportDestination: OracleExportDestination? = if request.exportResponse {
            try MCPServerViewModel.makeOracleExportDestination(
                workspace: workspace,
                windowID: targetWindow.windowID,
                tabID: tabID,
                lookupContext: tabContext.packaging.lookupContext ?? .visibleWorkspace
            )
        } else {
            nil
        }

        tabContext.historyTicket = historyTicket
        return (tabContext, exportDestination)
    }

    // MARK: - oracle_send

    func executeOracleSend(args: [String: Value], invocationContext: ToolInvocationContext) async throws -> Value {
        let request = try MCPOracleToolService.parseSend(args)

        let connectionID = invocationContext.connectionID
        let runPurpose: MCPRunPurpose = if let connectionID {
            await liveRunPurpose(connectionID)
        } else {
            .unknown
        }
        let targetWindow: WindowState? = if request.exportResponse || runPurpose == .agentModeRun {
            try requireTargetWindow()
        } else {
            nil
        }
        let metadata = invocationContext.metadata
        let resolvedContext = try resolveTabContextSnapshot(metadata)
        var tabContext: OracleSendTabContext? = nil

        if runPurpose != .agentModeRun, let chatID = request.chatID {
            try rebindChatSessionIfNeeded(metadata, chatID)
        }

        let context = try await requireCurrentTabContext(oracleSendToolName)
        if runPurpose == .agentModeRun, let targetWindow {
            let owner = await resolveAgentOracleOwner(tabID: context.tabID, targetWindow: targetWindow, tabContext: context)
            tabContext = try await oracleSendTabContext(
                from: context,
                owner: owner,
                origin: .oracleSend,
                mode: request.mode,
                attachmentRequests: request.attachments
            )
        } else {
            tabContext = try await oracleSendTabContext(
                from: context,
                origin: .oracleSend,
                mode: request.mode,
                attachmentRequests: request.attachments
            )
        }

        if runPurpose == .agentModeRun, let targetWindow, let invocationID = metadata.invocationID {
            let settlement = targetWindow.agentModeViewModel.oracleToolSettlementCallbacks(tabID: context.tabID, sessionID: tabContext?.agentModeSessionID, runID: tabContext?.agentModeRunID, invocationID: invocationID, toolName: oracleSendToolName)
            tabContext?.toolSettlement = settlement
        }

        let exportDestination: OracleExportDestination? = if request.exportResponse, let targetWindow {
            try MCPServerViewModel.makeOracleExportDestination(
                workspace: targetWindow.workspaceManager.activeWorkspace,
                windowID: targetWindow.windowID,
                tabID: tabContext?.tabID,
                lookupContext: tabContext?.packaging.lookupContext ?? .visibleWorkspace
            )
        } else {
            nil
        }

        await sendStageProgress(connectionID, oracleSendToolName, "starting", "Starting Oracle...")

        let capturedTabContext = tabContext
        var result: [String: Value]
        do {
            result = try await withHeartbeat(
                connectionID, oracleSendToolName, "waiting", "Waiting for Oracle response..."
            ) { try await sendChat(request.chatArgs, promptVM, capturedTabContext) }
        } catch OracleGroupClaimError.conflict {
            let caller = try? await backgroundCaller(args: args, invocation: invocationContext, tool: oracleSendToolName)
            guard let busy = await backgroundBusyAfterClaim(args: request.chatArgs, caller: caller) else { throw OracleGroupClaimError.conflict }
            return busy
        }

        if request.exportResponse {
            result = try await MCPOracleToolService.export(result, of: request, to: exportDestination, with: exportOracleResponse)
        }

        await sendStageProgress(connectionID, oracleSendToolName, "complete", "Oracle complete")
        return .object(result)
    }

    // MARK: - Shared helpers

    /// Optional export failures must not discard an already-settled Oracle response.
    /// Non-group cancellation retains its request-owned cancellation contract.
    func exportSettledOracleResponse(_ reply: [String: Value], request: OracleExportRequest) async throws -> [String: Value] {
        try await MCPOracleToolService.exportSettledOracleResponse(reply, export: exportOracleResponse, request: request)
    }

    private struct AgentOracleOwner {
        let agentSessionID: UUID?
        let runID: UUID?
        let worktreeBindingState: AgentSessionWorktreeBindingState
    }

    private func resolveAgentOracleOwner(
        tabID: UUID,
        targetWindow: WindowState,
        tabContext: TabContextSnapshot?
    ) async -> AgentOracleOwner {
        let agentModeViewModel = targetWindow.agentModeViewModel
        let storedSessionID = tabContext?.activeAgentSessionID
            ?? targetWindow.workspaceManager.composeTab(with: tabID)?.activeAgentSessionID
            ?? agentModeViewModel.session(for: tabID, createIfNeeded: false)?.activeAgentSessionID
        guard let storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: nil,
                runID: tabContext?.runID,
                worktreeBindingState: .notApplicable
            )
        }

        if let shared = agentModeViewModel.sharedLiveOwnerWorktreeBindingState(forAgentSessionID: storedSessionID, tabID: tabID) {
            return AgentOracleOwner(
                agentSessionID: storedSessionID,
                runID: tabContext?.runID,
                worktreeBindingState: shared
            )
        }

        let hydratedSession = await agentModeViewModel.ensureSessionReady(tabID: tabID)
        guard hydratedSession.activeAgentSessionID == storedSessionID else {
            return AgentOracleOwner(
                agentSessionID: storedSessionID,
                runID: tabContext?.runID ?? hydratedSession.runID,
                worktreeBindingState: .unavailable
            )
        }
        return AgentOracleOwner(
            agentSessionID: storedSessionID,
            runID: tabContext?.runID ?? hydratedSession.runID,
            worktreeBindingState: agentModeViewModel.worktreeBindingState(
                forAgentSessionID: storedSessionID,
                tabID: tabID
            )
        )
    }

    private func oraclePackagingLookupContext(for context: TabContextSnapshot) async throws -> WorkspaceLookupContext {
        if let authority = context.frozenFileToolAuthority {
            let targetWindow = try requireTargetWindow()
            try await authority.validate(
                workspaceManager: targetWindow.workspaceManager,
                store: targetWindow.promptManager.workspaceFileContextStore
            )
            return authority.lookupContext
        }
        return try await requiredOracleLookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: context.activeAgentSessionID,
                worktreeBindingState: context.worktreeBindingState
            )
        )
    }

    private func oraclePackagingLookupContext(owner: AgentOracleOwner) async throws -> WorkspaceLookupContext {
        try await requiredOracleLookupContext(
            source: AgentWorkspaceLookupContextSource(
                activeAgentSessionID: owner.agentSessionID,
                worktreeBindingState: owner.worktreeBindingState
            )
        )
    }

    private func requiredOracleLookupContext(
        source: AgentWorkspaceLookupContextSource
    ) async throws -> WorkspaceLookupContext {
        do {
            return try await AgentWorkspaceLookupContextResolver.requiredLookupContext(
                source: source,
                store: promptVM.workspaceFileContextStore
            )
        } catch {
            throw MCPError.invalidParams(error.localizedDescription)
        }
    }

    private func captureWindowBoundWorktreeScopeCheck(
        lookupContext: WorkspaceLookupContext,
        owner: AgentOracleOwner,
        fallbackBindings: [AgentSessionWorktreeBinding]?,
        workspaceID: UUID?,
        tabID: UUID,
        targetWindow: WindowState
    ) async throws -> (@MainActor @Sendable () async -> Bool)? {
        let expectedBindings = owner.worktreeBindingState.bindings ?? fallbackBindings
        guard let proof = try await OracleBoundWorktreeScopeProof.capture(
            lookup: lookupContext,
            expectedSessionID: owner.agentSessionID ?? lookupContext.bindingProjection?.sessionID,
            expectedBindings: expectedBindings,
            store: promptVM.workspaceFileContextStore
        ),
            let projection = lookupContext.bindingProjection
        else {
            return nil
        }
        let expectedCanonicalRoots = Set(projection.visibleLogicalRootRefs)
        let expectedBindingsFingerprint = AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(
            proof.bindings
        )
        let store = promptVM.workspaceFileContextStore
        return { [weak targetWindow, weak store] in
            guard let targetWindow,
                  let store,
                  !targetWindow.isClosing,
                  targetWindow.workspaceManager.activeWorkspaceID == workspaceID
            else { return false }
            let agentModeViewModel = targetWindow.agentModeViewModel
            let currentBindingState = agentModeViewModel.sharedLiveOwnerWorktreeBindingState(
                forAgentSessionID: proof.sessionID,
                tabID: tabID
            ) ?? agentModeViewModel.worktreeBindingState(
                forAgentSessionID: proof.sessionID,
                tabID: tabID
            )
            guard case let .hydrated(currentBindings) = currentBindingState,
                  AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(currentBindings)
                  == expectedBindingsFingerprint
            else { return false }
            guard await Set(store.rootRefs(scope: .visibleWorkspace)) == expectedCanonicalRoots else {
                return false
            }
            guard await proof.isScopeCurrent(requireOpenWatcherIngress: false) else {
                return false
            }
            let refreshedBindingState = agentModeViewModel.sharedLiveOwnerWorktreeBindingState(
                forAgentSessionID: proof.sessionID,
                tabID: tabID
            ) ?? agentModeViewModel.worktreeBindingState(
                forAgentSessionID: proof.sessionID,
                tabID: tabID
            )
            guard case let .hydrated(refreshedBindings) = refreshedBindingState,
                  AgentWorkspaceLookupContextSource.worktreeBindingFingerprint(refreshedBindings)
                  == expectedBindingsFingerprint
            else { return false }
            return !targetWindow.isClosing
                && targetWindow.workspaceManager.activeWorkspaceID == workspaceID
                && proof.isGenerationCurrent
        }
    }

    private func oracleSendTabContext(
        from context: TabContextSnapshot,
        owner: AgentOracleOwner = AgentOracleOwner(
            agentSessionID: nil,
            runID: nil,
            worktreeBindingState: .notApplicable
        ),
        origin: OracleSendOrigin,
        mode: String,
        attachmentRequests: [OracleAttachmentRequest] = []
    ) async throws -> OracleSendTabContext {
        let stabilizedContext = await stabilizedVirtualContext(context)
        let lookupContext = try await oraclePackagingLookupContext(for: stabilizedContext)
        let scopeCheck: (@MainActor @Sendable () async -> Bool)? = if origin == .askOracle {
            try await captureWindowBoundWorktreeScopeCheck(
                lookupContext: lookupContext,
                owner: owner,
                fallbackBindings: stabilizedContext.worktreeBindingState.bindings,
                workspaceID: stabilizedContext.workspaceID,
                tabID: stabilizedContext.tabID,
                targetWindow: requireTargetWindow()
            )
        } else {
            nil
        }
        let attachments = try await loadOracleImages(
            attachmentRequests,
            lookupContext: lookupContext,
            sessionAttachmentPaths: sessionAttachmentPaths(
                for: attachmentRequests,
                tabID: stabilizedContext.tabID,
                owner: owner
            )
        )
        let reviewGitContext = await promptVM.freezePromptGitReviewContext(
            workspaceID: stabilizedContext.workspaceID,
            tabID: stabilizedContext.tabID,
            sessionID: owner.agentSessionID,
            bindings: owner.worktreeBindingState.bindings ?? stabilizedContext.worktreeBindings,
            base: "HEAD"
        )
        let directPackaging = OracleSendPackagingContext(
            sourceTabID: stabilizedContext.tabID,
            sourceWorkspaceID: stabilizedContext.workspaceID,
            sourceSelectionRevision: stabilizedContext.selectionRevision,
            sourceAgentSessionID: owner.agentSessionID,
            sourceAgentRunID: owner.runID,
            promptText: stabilizedContext.promptText,
            selection: stabilizedContext.selection,
            lookupContext: lookupContext,
            reviewGitContext: reviewGitContext,
            provenance: .direct
        )
        let packaging = try await reviewPackaging(
            mode: mode,
            conversationTabID: stabilizedContext.tabID,
            conversationWorkspaceID: stabilizedContext.workspaceID,
            owner: owner,
            direct: directPackaging
        )
        var tabContext = OracleSendTabContext(
            tabID: stabilizedContext.tabID,
            workspaceID: stabilizedContext.workspaceID,
            origin: origin,
            agentModeSessionID: owner.agentSessionID,
            agentModeRunID: owner.runID,
            packaging: packaging,
            attachments: attachments
        )
        tabContext.worktreeScopeIsCurrent = scopeCheck
        return tabContext
    }

    /// Exact image files the owning Agent session attached itself; empty without an owner.
    private func sessionAttachmentPaths(
        for requests: [OracleAttachmentRequest],
        tabID: UUID,
        owner: AgentOracleOwner
    ) -> [String] {
        guard !requests.isEmpty, let targetWindow = try? requireTargetWindow() else { return [] }
        return targetWindow.agentModeViewModel.oracleAuthorizedAttachmentPaths(
            tabID: tabID,
            agentSessionID: owner.agentSessionID
        )
    }

    private func loadOracleImages(
        _ requests: [OracleAttachmentRequest],
        lookupContext: WorkspaceLookupContext,
        sessionAttachmentPaths: [String]
    ) async throws -> [OracleAttachment] {
        try await MCPOracleToolService.loadOracleImages(requests, store: promptVM.workspaceFileContextStore, lookupContext: lookupContext, sessionAttachmentPaths: sessionAttachmentPaths)
    }

    private func reviewPackaging(
        mode: String,
        conversationTabID: UUID,
        conversationWorkspaceID: UUID?,
        owner: AgentOracleOwner,
        direct: OracleSendPackagingContext
    ) async throws -> OracleSendPackagingContext {
        guard mode == "review" else { return direct }
        guard let delegated = try await resolveDelegatedReviewPackaging(
            conversationTabID,
            conversationWorkspaceID,
            owner.agentSessionID,
            owner.runID
        ) else {
            return direct
        }
        guard owner.agentSessionID != nil, owner.runID != nil else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging requires an exact Agent Mode session and run"
            )
        }
        guard delegated.sourceWorkspaceID == conversationWorkspaceID else {
            throw MCPError.invalidParams(
                "Delegated Oracle review packaging belongs to a different workspace"
            )
        }
        guard case .delegated = delegated.provenance else {
            throw MCPError.internalError(
                "Delegated Oracle review packaging is missing delegation provenance"
            )
        }
        return delegated
    }
}

extension MCPPhysicalOracleToolService {
    var backgroundRegistry: OracleBackgroundInvocationRegistry {
        OracleBackgroundInvocationRegistry.shared
    }

    func startBackgroundOracle(args: [String: Value], tabContext: OracleSendTabContext, caller: OracleBackgroundCaller, invocationID: UUID, publicationHandoff: MCPToolPublicationHandoff? = nil) async throws -> Value {
        let context = OracleViewModel.backgroundOracleContext(tabContext)
        let scopeCheck = context.worktreeScopeIsCurrent
        let execution = try oracleVM.agentOracleExecution(context: context) {
            try Task.checkCancellation()
            if let scopeCheck, await !scopeCheck() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            guard caller.bindingIsCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
            if let scopeCheck, await !scopeCheck() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
        }
        return try await backgroundControl.start(args: args, caller: caller, invocationID: invocationID, publicationHandoff: publicationHandoff, prepare: {
            try await execution.prepareBackground(args, context: context, worker: execution)
        })
    }

    var backgroundControl: OracleBackgroundControl {
        .init(store: oracleVM.oracleConversationStore, projectionMatches: backgroundProjectionMatches, querySnapshot: { query, caller in
            let live = await oracleVM.backgroundOracleQuerySnapshot(query)
            if live.0 != nil || live.1?.isFinalized == false { return .init(outcome: live.0, finalized: live.1?.isFinalized == true, text: live.1?.content) }
            guard let history = backgroundHistory(for: caller) else { return .init(outcome: nil, finalized: false, text: nil) }
            return await history.querySnapshot(query)
        }, scopedQuerySnapshot: { context, caller in
            guard context.query.sessionID == context.member.memberID.rawValue else {
                return .init(outcome: nil, finalized: false, text: nil)
            }
            if let index = try? oracleVM.validatedOracleProjectionIndex(
                member: context.member, group: context.group,
                workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID
            ) {
                let projection = oracleVM.sessions[index]
                guard projection.agentModeSessionID == context.provenance.agentSessionID,
                      projection.agentModeRunID == context.provenance.agentRunID
                else { return .init(outcome: nil, finalized: false, text: nil) }
            }
            let live = await oracleVM.backgroundOracleQuerySnapshot(context.query)
            if live.0 != nil {
                return .init(outcome: live.0, finalized: live.1?.isFinalized == true, text: live.1?.content)
            }
            if live.1?.isFinalized == false {
                return .init(outcome: nil, finalized: false, text: nil)
            }
            guard let history = backgroundHistory(for: caller) else {
                return .init(outcome: nil, finalized: false, text: nil)
            }
            return await history.querySnapshot(context)
        }, recoverStandalone: { handle, caller in
            guard let workspace = oracleVM.workspaceManager.workspace(withID: caller.owner.workspaceID) else { return .notFound }
            return await oracleVM.chatData.recoverStandaloneTurn(
                chatID: handle.chatID, turnID: handle.turnID, workspace: workspace,
                tabID: caller.owner.binding.tabID, agentSessionID: caller.owner.binding.sessionID
            )
        }, resolveOwnedStandaloneChatID: { raw, caller in
            await backgroundHistory(for: caller)?.ownedStandaloneChatID(raw)
        })
    }

    private func backgroundHistory(for caller: OracleBackgroundCaller) -> OracleConversationHistory? {
        guard let workspace = oracleVM.workspaceManager.workspace(withID: caller.owner.workspaceID) else { return nil }
        return OracleConversationHistory(
            workspace: workspace,
            data: oracleVM.chatData,
            tabID: caller.owner.binding.tabID,
            sessionID: caller.owner.binding.sessionID,
            runID: caller.runID
        )
    }

    func backgroundBusyAfterClaim(args: [String: Value], caller: OracleBackgroundCaller?) async -> Value? {
        await backgroundControl.backgroundBusyAfterClaim(args: args, caller: caller)
    }

    func backgroundBusyContinuation(chatID: String, caller: OracleBackgroundCaller) async -> Value? {
        await backgroundControl.backgroundBusyContinuation(chatID: chatID, caller: caller)
    }

    func executeBackgroundOracleControl(args: [String: Value], invocation: ToolInvocationContext, cancel: Bool) async throws -> Value {
        let caller = try await backgroundCaller(args: args, invocation: invocation, tool: cancel ? askOracleToolName : oracleChatLogToolName)
        return try await backgroundControl.executeBackgroundOracleControl(args: args, caller: caller, cancel: cancel)
    }

    private func backgroundProjectionMatches(_ group: OracleGroupDocument, provenance: OracleBackgroundExecution, caller: OracleBackgroundCaller) -> Bool {
        for member in group.members {
            do {
                if let index = try oracleVM.validatedOracleProjectionIndex(member: member, group: group, workspaceID: caller.owner.workspaceID, tabID: caller.owner.binding.tabID) {
                    let projection = oracleVM.sessions[index]
                    guard projection.agentModeSessionID == provenance.agentSessionID,
                          projection.agentModeRunID == provenance.agentRunID else { return false }
                }
            } catch { return false }
        }
        return true
    }

    func captureHistoryAdmission(_ args: [String: Value]) throws -> OracleHistoryAdmission.Ticket? {
        guard try OracleBackgroundContract.operation(args, read: false) == "send",
              let id = oracleVM.workspaceManager.activeWorkspaceID else { return nil }
        return try OracleHistoryAdmission.shared.capture(workspaceID: id)
    }

    func executeAskOracle(args: [String: Value], invocationContext: ToolInvocationContext, historyTicket: OracleHistoryAdmission.Ticket? = nil) async throws -> Value {
        let admission = try historyTicket ?? captureHistoryAdmission(args)
        var capturedScopeCheck: (@MainActor @Sendable () async -> Bool)?
        let requireReplyAuthority: @MainActor @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            if let capturedScopeCheck, await !capturedScopeCheck() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
            try await requireLiveReply()
            if let capturedScopeCheck, await !capturedScopeCheck() {
                throw MCPFileToolAuthorityFailure.worktreeScopeUnavailable
            }
        }
        let result = try await MCPAgentOracleTool(
            capture: {
                let (tabContext, exportDestination) = try await captureAskOracle($0, historyTicket: admission)
                capturedScopeCheck = tabContext.worktreeScopeIsCurrent
                return (tabContext, exportDestination)
            },
            sendChat: { try await sendChat($0, promptVM, $1) },
            unsupportedBackground: { OracleBackgroundControl.backgroundEnvelope(.unsupported, reason: $0) },
            backgroundCaller: backgroundCaller, admitsStart: { $0.admitsStart() }, backgroundControl: executeBackgroundOracleControl,
            startBackground: startBackgroundOracle, busyContinuation: backgroundBusyContinuation, busyAfterClaim: backgroundBusyAfterClaim,
            sendStageProgress: sendStageProgress, withHeartbeat: withHeartbeat,
            export: { request in
                try await requireReplyAuthority()
                return try await GeneratedOracleExportFileWriter(
                    store: promptVM.workspaceFileContextStore,
                    requireCreateAuthority: requireReplyAuthority
                ).exportOracleResponse(request)
            }
        ).executeAskOracle(args: args, invocationContext: invocationContext)
        try await requireReplyAuthority()
        return result
    }
}
