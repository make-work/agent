import RepoPromptSettingsCore
import SwiftUI

struct ModelPolicySuggestionsView: View {
    let workspaceID: UUID

    var body: some View {
        WorkspaceSuggestions(workspaceID: workspaceID).id(workspaceID)
    }
}

private struct WorkspaceSuggestions: View {
    let workspaceID: UUID
    @ObservedObject private var settings = GlobalSettingsStore.shared
    @State private var review: ModelPolicyReview?
    @State private var draft = ""
    @State private var message: String?

    init(workspaceID: UUID) {
        self.workspaceID = workspaceID
    }

    var body: some View {
        let inbox = settings.policyInbox(workspaceID)
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Allow agents to suggest model policy changes in all workspaces", isOn: Binding(
                get: { settings.modelPolicySuggestionsEnabled },
                set: { enabled in
                    message = settings.setModelPolicySuggestionsEnabled(enabled) ? nil : "Couldn’t save suggestion settings."
                }
            ))
            if inbox.canUndo {
                Button("Undo last saved suggestion") {
                    finish(settings.undoPolicySuggestion(inbox, workspaceID: workspaceID))
                }.disabled(review != nil)
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            }
            ForEach(inbox.pending) { item in
                GroupBox {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Agent session \(item.author.uuidString)").font(.caption).textSelection(.enabled)
                        Text(item.reason)
                        Text("Append: \(item.addition)").fontWeight(.medium)
                        if let review, review.suggestion.id == item.id {
                            Text("Workspace policy for future choices · Leave out secrets").font(.caption)
                            TextEditor(text: $draft).frame(minHeight: 78)
                            HStack {
                                Button("Save") {
                                    finish(settings.savePolicyReview(review, text: draft, workspaceID: workspaceID))
                                }.disabled(draft == review.original.text || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                Button("Cancel") { closeReview() }
                            }
                        } else {
                            HStack {
                                Button("Review") {
                                    message = nil
                                    review = settings.reviewPolicySuggestion(item.id, workspaceID: workspaceID)
                                    draft = review?.draft ?? ""
                                }.disabled(review != nil)
                                Button("Dismiss") {
                                    message = settings.dismissPolicySuggestion(item.id, workspaceID: workspaceID) ? nil : "Couldn’t dismiss suggestion."
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onChange(of: inbox.pending) { _, pending in
            if let review, !pending.contains(review.suggestion) {
                closeReview()
            }
        }
    }

    private func closeReview() {
        review = nil
        draft = ""
    }

    private func finish(_ result: GlobalSettingsStore.ReviewResult) {
        switch result {
        case .saved:
            message = nil
            closeReview()
        case .sensitive:
            message = "Remove possible credentials from the draft or existing policy before saving."
        case .conflict:
            message = "Policy not changed. Check the current policy and review again."
        case .inboxWriteFailed:
            message = "Policy changed, but the suggestion and Undo couldn’t be updated."
            closeReview()
        }
    }
}
