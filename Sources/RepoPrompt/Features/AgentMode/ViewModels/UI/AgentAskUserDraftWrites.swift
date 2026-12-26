import Foundation
import RepoPromptAgentRuntime

/// Keep edits visible until the session actor has applied them. Submit joins the same
/// per-questionnaire ordering so it cannot overtake the last click.
@MainActor
final class AgentAskUserDraftWrites {
    private struct Pending {
        var drafts: [String: AgentAskUserDraft] = [:]
        var tail: Task<Void, Never>?
        var count = 0
    }

    private var pending: [UUID: Pending] = [:]

    func draft(_ interactionID: UUID, _ questionID: String) -> AgentAskUserDraft? {
        pending[interactionID]?.drafts[questionID]
    }

    func write(_ interactionID: UUID, _ questionID: String, _ draft: AgentAskUserDraft, apply: @escaping @MainActor () async -> Void) {
        pending[interactionID, default: Pending()].drafts[questionID] = draft
        pending[interactionID]?.count += 1
        let previous = pending[interactionID]?.tail
        pending[interactionID]?.tail = Task {
            await previous?.value
            await apply()
            pending[interactionID]?.count -= 1
            if pending[interactionID]?.count == 0 { pending[interactionID] = nil }
        }
    }

    func resolve(_ interactionID: UUID, apply: @escaping @MainActor () async -> Void) {
        let tail = pending[interactionID]?.tail
        Task {
            await tail?.value
            await apply()
        }
    }
}
