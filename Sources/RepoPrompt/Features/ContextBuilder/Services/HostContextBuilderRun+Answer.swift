import Foundation
import RepoPromptAIContracts
import RepoPromptWorkspaceContext

extension HostContextBuilderRun {
    /// Asks Oracle for the plan, answer or review that follows discovery, about the saved context.
    /// The chat belongs to the owner of `history`.
    func answer(
        _ execution: ResolvedOracleExecution, mode: HeadlessMode, prompt: String, chatName: String = "Context Builder",
        history: OracleConversationHistory, resolver: OracleExecutionResolver, runtime: OracleHeadlessRuntime,
        selectionRevision: UInt64, finalReviewAuthorization: ContextBuilderFinalReviewAuthorization? = nil,
        toolSettlement: OracleToolSettlementCallbacks? = nil,
        requireSavable: (@MainActor @Sendable () async throws -> Void)? = nil,
        requireCommit: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws -> ChatSendReply {
        try await requireCommit()
        let userPrompt = execution.roster.count > 1 ? ContextBuilderFrozenOraclePack.prompt(for: mode, prompt: prompt) : prompt
        func packaging(_ message: AIMessage?) -> OracleSendPackagingContext {
            .init(
                sourceTabID: tab.id,
                sourceWorkspaceID: history.workspace.id,
                sourceSelectionRevision: selectionRevision,
                sourceAgentSessionID: history.sessionID,
                sourceAgentRunID: history.runID,
                promptText: userPrompt,
                selection: tab.selection,
                lookupContext: lookup,
                reviewGitContext: reviewGitContext,
                prebuiltAIMessage: message,
                provenance: .direct
            )
        }
        let message = try await OraclePromptPackaging.package(
            execution.promptConfiguration,
            source: packaging(nil),
            store: files,
            conversation: [.init(role: .user, content: userPrompt)],
            contextBuilderMode: mode,
            finalReviewAuthorization: finalReviewAuthorization
        )
        let executor = OracleConversationExecution(
            store: AppDomainRuntimeComposition.shared.oracleConversationStore,
            groupRuntime: AppDomainRuntimeComposition.shared.oracleGroupRuntime,
            history: history,
            resolver: resolver,
            runtime: runtime,
            files: files,
            requireCurrent: requireCommit,
            requireSavable: requireSavable
        )
        var context = OracleSendTabContext(
            tabID: tab.id,
            workspaceID: history.workspace.id,
            origin: .askOracle,
            agentModeSessionID: history.sessionID,
            agentModeRunID: history.runID,
            activationPolicy: .background,
            packaging: packaging(message)
        )
        context.toolSettlement = toolSettlement
        return try await executor.sendContextBuilder(execution, mode: mode, chatName: chatName, context: context)
    }
}
