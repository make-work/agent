import RepoPromptSettingsCore
import SwiftUI

package struct SavedSubscriptionAccounts: View {
    @ObservedObject private var store: GlobalSettingsStore
    private let backend: SubscriptionBackend

    package init(store: GlobalSettingsStore, backend: SubscriptionBackend) {
        self.store = store
        self.backend = backend
    }

    static func visibleSnapshot(for backend: SubscriptionBackend, catalog: SubscriptionProfileCatalog?) -> SubscriptionAccountSettingsSnapshot? {
        let snapshot = SubscriptionAccountSettingsSnapshot(backend: backend, catalog: catalog)
        return snapshot.rows.isEmpty && snapshot.defaultSelection != nil ? nil : snapshot
    }

    package var body: some View {
        if let snapshot = Self.visibleSnapshot(for: backend, catalog: try? store.subscriptionProfileCatalog()) {
            if snapshot.defaultSelection == nil {
                Text("Saved account preferences are unavailable.")
            } else {
                VStack(alignment: .leading) {
                    Text("Saved accounts").font(.headline)
                    Text(
                        snapshot.gate == .codexIdentityAndIsolationUnverified
                            ? "Read-only. Codex account identity and isolation are unverified."
                            : "Read-only. Claude Code account identity is unverified."
                    )
                    .foregroundStyle(.secondary)
                    .font(.caption)
                    if case .legacy? = snapshot.defaultSelection {
                        LabeledContent("Existing CLI account", value: "Saved default")
                    }
                    ForEach(snapshot.rows) { row in
                        LabeledContent(row.label) {
                            if row.isArchived {
                                Text("Archived")
                            } else if row.isDefault {
                                Text("Saved default")
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
