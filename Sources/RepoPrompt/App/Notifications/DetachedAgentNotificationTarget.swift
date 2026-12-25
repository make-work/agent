import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Applies a notification action to a live session that no window presents.
///
/// The writer is admitted once. Every answer then goes through that writer's own interaction runtime,
/// which re-checks the command and the exact pending id, so a detached session accepts nothing the
/// in-app card would refuse.
@MainActor
final class DetachedAgentNotificationTarget: AgentNotificationActionTarget {
    /// The reply may have been saved or accepted before the failure, so this must not suggest resending blindly.
    static let unconfirmedReplyMessage = "Couldn't confirm your reply was sent. Open the session in RepoPrompt to check before sending it again."

    private let writer: AgentSessionRuntimeStore.Writer
    private let host: AgentSessionRuntimeHost
    private let command: AgentSessionRuntimeStore.Command
    private let interactions: AgentSessionInteractionRuntime
    private let replyWasNotConfirmed: @MainActor @Sendable () -> Void

    init?(
        _ resolved: RemoteDetachedCanonicalHostResolver.ResolvedWriter,
        replyWasNotConfirmed: @escaping @MainActor @Sendable () -> Void
    ) {
        guard let interactions = resolved.writer.scope.installedInteractions,
              let command = try? resolved.writer.admitCommand().get()
        else { return nil }
        writer = resolved.writer
        host = resolved.host
        self.command = command
        self.interactions = interactions
        self.replyWasNotConfirmed = replyWasNotConfirmed
    }

    private var session: AgentTabSession {
        writer.session
    }

    func notificationSession(tabID: UUID) -> AgentTabSession? {
        session.tabID == tabID ? session : nil
    }

    func notificationSessionIsMCPControlled(tabID _: UUID) -> Bool {
        session.mcpControlContext != nil
    }

    func notificationSubmitApproval(tabID _: UUID, requestID: UUID, decision: AgentApprovalDecision) -> Bool {
        interactions.submitApprovalDecision(command: command, requestID: requestID, decision: decision)
    }

    func notificationDeclinePermissions(tabID _: UUID, requestID: UUID) -> Bool {
        interactions.submitPermissionsDecision(command: command, requestID: requestID, decision: .decline)
    }

    func notificationSubmitAskUser(
        tabID _: UUID,
        interactionID: UUID,
        draftsByQuestionID: [String: AgentAskUserDraft]
    ) throws -> Bool {
        try interactions.submitAskUserResponse(
            command: command, interactionID: interactionID, draftsByQuestionID: draftsByQuestionID
        )
    }

    func notificationSkipAskUser(tabID _: UUID, interactionID: UUID) -> Bool {
        interactions.skipAskUser(command: command, interactionID: interactionID)
    }

    func notificationSubmitUserInput(tabID _: UUID, requestID: UUID, answers: [String: [String]]) -> Bool {
        interactions.submitUserInputResponse(
            command: command,
            requestID: requestID,
            response: AgentRequestUserInputResponse(answersByQuestionID: answers)
        )
    }

    /// Delivery is asynchronous without a composer. Bind the reply to the instruction wait or finished
    /// turn the resolver just validated, and tell the user when delivery cannot be confirmed.
    func notificationSubmitInstruction(tabID _: UUID, text: String) -> Bool {
        let instructionID = AgentPendingInteractionDescriptor.make(from: session)?.id
        let turnMarker = AgentNotificationTurnMarker.make(from: session)
        let stopFence = AgentRunStartStopFence(session: session)
        let isCurrent: @MainActor () -> Bool = { [writer, host, command] in
            !WindowStatesManager.shared.isTerminating && command.isCurrent
                && stopFence.permitsStart(of: writer.session)
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
        }
        let revalidate: @MainActor () async throws -> Void = {
            guard isCurrent() else { throw CancellationError() }
        }
        Task { @MainActor [writer, host, command, replyWasNotConfirmed] in
            do {
                if let instructionID {
                    _ = try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                        writer: writer, host: host, command: command, text: text, workflow: nil,
                        expectedInstructionID: instructionID,
                        isTargetCurrent: isCurrent, revalidateTarget: revalidate
                    )
                } else {
                    guard AgentNotificationTurnMarker.make(from: writer.session) == turnMarker else {
                        throw CancellationError()
                    }
                    _ = try await AgentMCPCanonicalSessionResolver.submitDetachedIdleInput(
                        writer: writer, host: host, command: command, text: text, workflow: nil,
                        resident: true, ownsPendingStart: false,
                        isTargetCurrent: isCurrent, revalidateTarget: revalidate
                    )
                }
            } catch {
                replyWasNotConfirmed()
            }
        }
        return true
    }
}
