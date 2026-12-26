import Foundation
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Presentation callers forward accounting to the runtime and schedule saves only when a durable
/// turn report was appended. The runtime can perform all accounting without constructing this VM.
@MainActor
extension AgentModeViewModel {
    func ingestNonCodexTurnFinalization(
        promptTokens: Int?,
        completionTokens: Int?,
        contextUsedTokens: Int?,
        modelContextWindow: Int?,
        tabID: UUID
    ) async {
        _ = await runtimeHost.w25IngestNonCodexTurnFinalization(
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            contextUsedTokens: contextUsedTokens,
            modelContextWindow: modelContextWindow,
            tabID: tabID
        )
    }

    func ingestNonCodexTurnFinalization(promptTokens: Int?, completionTokens: Int?, contextUsedTokens: Int?, modelContextWindow: Int?, session: TabSession) {
        let host = runtimeHost
        Task {
            _ = await host.w25IngestNonCodexTurnFinalization(
                promptTokens: promptTokens,
                completionTokens: completionTokens,
                contextUsedTokens: contextUsedTokens,
                modelContextWindow: modelContextWindow,
                session: session
            )
        }
    }

    func startNonCodexTurnAccountingIfNeeded(forTabID tabID: UUID, initialMessage: String) async {
        _ = await runtimeHost.w25StartNonCodexTurnAccountingIfNeeded(forTabID: tabID, initialMessage: initialMessage)
    }

    func startNonCodexTurnAccountingIfNeeded(for session: TabSession, initialMessage: String) {
        let host = runtimeHost
        Task {
            _ = await host.w25StartNonCodexTurnAccountingIfNeeded(for: session, initialMessage: initialMessage)
        }
    }
}
