import RepoPromptAgentRuntime

/// Answers given on a question card that the session, off the main actor, has not taken yet.
/// The card shows them at once, so the next edit builds on them. Edits and the submission reach
/// the session in the order they were made.
@MainActor
final class AgentAskUserEdits {
    private let show: @MainActor (AgentAskUserPendingState) -> Void
    private var untaken: AgentAskUserPendingState?
    private var lastSend: Task<Void, Never>?
    private var sendCount = 0

    init(show: @escaping @MainActor (AgentAskUserPendingState) -> Void) {
        self.show = show
    }

    /// `send` returns the session's own answers, which replace the edit if the session refused it.
    func edit(_ edited: AgentAskUserPendingState, send: @escaping @MainActor () async -> AgentAskUserPendingState?) {
        untaken = edited
        show(edited)
        enqueue(send)
    }

    /// `send` returns the session's own answers if the question is still open.
    func submit(_ send: @escaping @MainActor () async -> AgentAskUserPendingState?) {
        enqueue(send)
    }

    /// Session state read before it took the newest edit must not undo that edit on the card.
    func applied(to pending: AgentAskUserPendingState) -> AgentAskUserPendingState {
        guard var edited = untaken, edited.id == pending.id else { return pending }
        edited.timeoutStartedAt = pending.timeoutStartedAt
        return edited
    }

    private func enqueue(_ send: @escaping @MainActor () async -> AgentAskUserPendingState?) {
        sendCount += 1
        let number = sendCount
        let previous = lastSend
        lastSend = Task {
            await previous?.value
            let taken = await send()
            guard number == sendCount else { return }
            untaken = nil
            lastSend = nil
            if let taken { show(taken) }
        }
    }
}
