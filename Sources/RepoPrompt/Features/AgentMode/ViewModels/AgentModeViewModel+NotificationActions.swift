import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Notification-action capability surface. Every mutator re-checks the exact pending id and reports
/// whether *that* interaction was consumed, and every path forwards to the same API the in-app card
/// uses.
@MainActor
extension AgentModeViewModel: AgentNotificationActionTarget {
    func notificationSession(tabID: UUID) -> AgentTabSession? {
        runtimeHost.w25NotificationSessionSync(tabID: tabID)
    }

    func notificationSessionIsMCPControlled(tabID: UUID) -> Bool {
        runtimeHost.w25NotificationSessionIsMCPControlledSync(tabID: tabID)
    }

    func notificationSubmitApproval(tabID: UUID, requestID: UUID, decision: AgentApprovalDecision) -> Bool {
        runtimeHost.w25NotificationSubmitApprovalSync(
            tabID: tabID,
            requestID: requestID,
            decision: decision,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationDeclinePermissions(tabID: UUID, requestID: UUID) -> Bool {
        runtimeHost.w25NotificationDeclinePermissionsSync(
            tabID: tabID,
            requestID: requestID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSubmitAskUser(
        tabID: UUID,
        interactionID: UUID,
        draftsByQuestionID: [String: AgentAskUserDraft]
    ) throws -> Bool {
        try runtimeHost.w25NotificationSubmitAskUserSync(
            tabID: tabID,
            interactionID: interactionID,
            draftsByQuestionID: draftsByQuestionID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSkipAskUser(tabID: UUID, interactionID: UUID) -> Bool {
        runtimeHost.w25NotificationSkipAskUserSync(
            tabID: tabID,
            interactionID: interactionID,
            approvalStore: applyEditsApprovalStore
        )
    }

    func notificationSubmitUserInput(tabID: UUID, requestID: UUID, answers: [String: [String]]) -> Bool {
        runtimeHost.w25NotificationSubmitUserInputSync(
            tabID: tabID,
            requestID: requestID,
            answers: answers,
            approvalStore: applyEditsApprovalStore
        )
    }

    /// Sends `text` through the composer submission path, including the waiting-instruction resume.
    func notificationSubmitInstruction(tabID: UUID, text: String) -> Bool {
        // A notification reply is local user input but supplies only its own text.
        submitUserTurn(text: text, tabID: tabID, remoteAttachments: []) == .submitted
    }
}
