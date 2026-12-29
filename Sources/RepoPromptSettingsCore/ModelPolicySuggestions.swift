import Foundation

/// Closed vocabulary: neither a session title nor arbitrary tool input becomes durable advice.
package struct ModelPolicySuggestion: Codable, Equatable, Identifiable, Sendable {
    package enum Evidence: String, Codable, CaseIterable, Sendable {
        case inventory = "inventory_coverage_confirmed"
        case patch = "patch_tests_passed"
        case review = "review_bug_reproduced"
        case design = "design_prototype_passed_tests"

        var subject: String {
            switch self {
            case .inventory: "inventory"
            case .patch: "patch"
            case .review: "review"
            case .design: "design"
            }
        }

        var outcome: String {
            switch self {
            case .inventory: "Review confirmed inventory coverage"
            case .patch: "Patch tests passed"
            case .review: "A bug found in review was reproduced"
            case .design: "The design prototype passed tests"
            }
        }
    }

    package enum Edit: String, Codable, CaseIterable, Sendable {
        case explore, engineer, design, pair
    }

    package let id: UUID
    package let author: UUID
    package let evidence: Evidence
    package let edit: Edit

    package var reason: String {
        "Agent reports: \(evidence.outcome) using the \(edit.rawValue.capitalized) default."
    }

    package var addition: String {
        "For \(evidence.subject) tasks, prefer the \(edit.rawValue.capitalized) default model."
    }
}

package struct ModelPolicyInbox: Codable, Equatable {
    struct Undo: Codable, Equatable {
        let workspaceID: UUID
        let previousOverride: String?
        let revision: UUID?
        let text: String
        let inherited: Bool

        func matches(_ snapshot: ModelPolicySnapshot) -> Bool {
            workspaceID == snapshot.workspaceID && revision != nil && revision == snapshot.revision
                && text == snapshot.text && inherited == snapshot.isInherited
        }
    }

    package internal(set) var pending: [ModelPolicySuggestion] = []
    var undo: Undo?
    package var canUndo: Bool {
        undo != nil
    }
}

package struct ModelPolicyReview {
    package let suggestion: ModelPolicySuggestion
    package let original: ModelPolicySnapshot
    package var draft: String {
        original.text.isEmpty ? suggestion.addition : original.text + "\n" + suggestion.addition
    }
}

package extension GlobalSettingsStore {
    var modelPolicySuggestionsEnabled: Bool {
        persistenceBlockReason == nil && !isPendingPreservingMigrationRetry && (scalarPreferences.agentMode?.modelPolicySuggestionsEnabled ?? true)
    }

    func setModelPolicySuggestionsEnabled(_ enabled: Bool) -> Bool {
        commitPolicyInbox { $0.modelPolicySuggestionsEnabled = enabled }
    }

    func policyInbox(_ workspaceID: UUID) -> ModelPolicyInbox {
        scalarPreferences.agentMode?.modelPolicyInboxes?[workspaceID.uuidString] ?? ModelPolicyInbox()
    }

    private func storeInbox(_ inbox: ModelPolicyInbox, workspaceID: UUID, deferred: Bool = false) -> Bool {
        commitPolicyInbox(deferred: deferred) { settings in
            if settings.modelPolicyInboxes == nil {
                settings.modelPolicyInboxes = [:]
            }
            settings.modelPolicyInboxes?[workspaceID.uuidString] = inbox == ModelPolicyInbox() ? nil : inbox
        }
    }

    /// One pending proposal per task and role, regardless of caller or retry count.
    func proposePolicy(workspaceID: UUID, author: UUID, evidence: ModelPolicySuggestion.Evidence, edit: ModelPolicySuggestion.Edit) -> Bool {
        guard modelPolicySuggestionsEnabled else { return false }
        var inbox = policyInbox(workspaceID)
        if inbox.pending.contains(where: { $0.evidence == evidence && $0.edit == edit }) {
            return true
        }
        let proposal = ModelPolicySuggestion(id: UUID(), author: author, evidence: evidence, edit: edit)
        inbox.pending.append(proposal)
        return storeInbox(inbox, workspaceID: workspaceID, deferred: true)
    }

    func dismissPolicySuggestion(_ id: UUID, workspaceID: UUID) -> Bool {
        var inbox = policyInbox(workspaceID)
        guard inbox.pending.contains(where: { $0.id == id }) else { return false }
        inbox.pending.removeAll { $0.id == id }
        return storeInbox(inbox, workspaceID: workspaceID)
    }

    func reviewPolicySuggestion(_ id: UUID, workspaceID: UUID) -> ModelPolicyReview? {
        guard let suggestion = policyInbox(workspaceID).pending.first(where: { $0.id == id }) else { return nil }
        return ModelPolicyReview(suggestion: suggestion, original: modelPolicy(workspaceID: workspaceID))
    }

    enum ReviewResult: Equatable { case saved, conflict, sensitive, inboxWriteFailed }

    /// Only human edits and the prior override can contain free text. Never log matches.
    private func safeForPolicyHistory(_ text: String) -> Bool {
        let credential = #"(?i)(?:-----BEGIN [^-]*PRIVATE KEY|\b(?:bearer\s+|(?:api[_ -]?key|access[_ -]?token|password|secret|token)\s*[:=]|sk-|gh[pousr]_|github_pat_|xox[baprs]-)\S*|://[^/\s]+:[^/\s]+@|[A-Za-z0-9+/=_-]{40,})"#
        return text.range(of: credential, options: .regularExpression) == nil
    }

    func savePolicyReview(_ review: ModelPolicyReview, text: String, workspaceID: UUID) -> ReviewResult {
        var inbox = policyInbox(workspaceID)
        guard safeForPolicyHistory(text), review.original.isInherited || safeForPolicyHistory(review.original.text) else { return .sensitive }
        guard review.original.workspaceID == workspaceID, inbox.pending.contains(review.suggestion),
              text != review.original.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let saved = setModelPolicy(text, expected: review.original) else { return .conflict }
        inbox.pending.removeAll { $0.id == review.suggestion.id }
        inbox.undo = .init(
            workspaceID: workspaceID,
            previousOverride: review.original.isInherited ? nil : review.original.text,
            revision: saved.revision,
            text: saved.text,
            inherited: saved.isInherited
        )
        return storeInbox(inbox, workspaceID: workspaceID) ? .saved : .inboxWriteFailed
    }

    /// Compare the displayed receipt too: a newer Save may have replaced Undo in another window.
    func undoPolicySuggestion(_ displayed: ModelPolicyInbox, workspaceID: UUID) -> ReviewResult {
        var inbox = policyInbox(workspaceID)
        let current = modelPolicy(workspaceID: workspaceID)
        guard let undo = displayed.undo, inbox.undo == undo, undo.matches(current), safeForPolicyHistory(undo.previousOverride ?? ""),
              setModelPolicy(undo.previousOverride, expected: current) != nil else { return .conflict }
        inbox.undo = nil
        return storeInbox(inbox, workspaceID: workspaceID) ? .saved : .inboxWriteFailed
    }
}
