import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentSessionComposerSubmitClaim {
    var foregroundDraftCarrier: ComposeTabState? {
        foregroundDraftCarrierStorage as? ComposeTabState
    }

    var canonicalHost: AgentSessionRuntimeHost? {
        guard let host = scope.executableHost, host.workspaceActivation != nil else { return nil }
        return host
    }
}

@MainActor
extension AgentSessionComposerSubmitRuntime {
    func claim(
        _ attempt: AgentComposerSubmitAttempt,
        command suppliedCommand: AgentSessionRuntimeStore.Command? = nil,
        presentationRejection: String? = nil,
        foregroundDraftCarrier: ComposeTabState?,
        publishesPresentation: Bool = true,
        awaitsExecutor: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) -> AgentSessionComposerSubmitClaimResult {
        claim(
            attempt,
            command: suppliedCommand,
            presentationRejection: presentationRejection,
            foregroundDraftCarrierStorage: foregroundDraftCarrier,
            publishesPresentation: publishesPresentation,
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
    }
}
