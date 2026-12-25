import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Async notification-action convenience helpers on `AgentModeViewModel`.
/// Live notification dispatch routes directly through `runtimeHost.w25DispatchPresentedNotificationAction`.
@MainActor
extension AgentModeViewModel {
    func notificationSessionIsMCPControlled(tabID: UUID) -> Bool {
        w25_tabSessionSnapshotsByTabID[tabID]?.isMCPControlled == true
    }

    func notificationSubmitApproval(tabID: UUID, requestID: UUID, decision: AgentApprovalDecision) async -> Bool {
        await runtimeHost.w25NotificationSubmitApprovalSync(
            tabID: tabID,
            requestID: requestID,
            decision: decision,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationDeclinePermissions(tabID: UUID, requestID: UUID) async -> Bool {
        await runtimeHost.w25NotificationDeclinePermissionsSync(
            tabID: tabID,
            requestID: requestID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSubmitAskUser(
        tabID: UUID,
        interactionID: UUID,
        draftsByQuestionID: [String: AgentAskUserDraft]
    ) async throws -> Bool {
        try await runtimeHost.w25NotificationSubmitAskUserSync(
            tabID: tabID,
            interactionID: interactionID,
            draftsByQuestionID: draftsByQuestionID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSkipAskUser(tabID: UUID, interactionID: UUID) async -> Bool {
        await runtimeHost.w25NotificationSkipAskUserSync(
            tabID: tabID,
            interactionID: interactionID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSubmitUserInput(tabID: UUID, requestID: UUID, answers: [String: [String]]) async -> Bool {
        await runtimeHost.w25NotificationSubmitUserInputSync(
            tabID: tabID,
            requestID: requestID,
            answers: answers,
            approvalStore: applyEditsApprovalStore
        )
    }

    /// Sends `text` through the composer submission path, including the waiting-instruction resume.
    func notificationSubmitInstruction(tabID: UUID, text: String) async -> Bool {
        // A notification reply is local user input but supplies only its own text.
        await submitUserTurn(text: text, tabID: tabID, remoteAttachments: []) == .submitted
    }
}
