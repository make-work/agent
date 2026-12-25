import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

#if DEBUG
    /// The store calls of `UpgradeAndBackTests` that differ between versions.
    /// `Scripts/Fixtures/UpgradeAndBackStores73.swift` takes this file's place in build 73.
    @MainActor
    enum UpgradeAndBackStores {
        static let savesUnsentText = true

        static func rename(
            _ id: UUID, to name: String, in workspace: AgentSessionWorkspaceDescriptor, chats: AgentSessionDataService
        ) async throws {
            try await chats.renameAgentSession(id: id, to: name, for: workspace, isWanted: { true })
        }

        static func typeWithoutSending(
            _ draft: AgentQueuedDraft, tab: UUID, in workspace: AgentSessionWorkspaceDescriptor, root: URL
        ) async {
            let store = await openUnsentText(workspace, root: root)
            await AgentSessionActor.run {
                let owner = AgentSessionRuntimeStore(deletionStatus: { _ in .live }, reconcileContextWindow: { _ in }).makeScope()
                store.record(draft, for: tab, in: workspace.id, by: owner.drafts)
            }
            await store.synchronize(workspace.id)
        }

        static func unsentText(
            tabs: [UUID], in workspace: AgentSessionWorkspaceDescriptor, root: URL
        ) async -> [UUID: AgentQueuedDraft] {
            let store = await openUnsentText(workspace, root: root)
            return tabs.reduce(into: [:]) { $0[$1] = store.claim($1, in: workspace.id, for: nil, where: { _ in true }).last?.draft }
        }

        private static func openUnsentText(_ workspace: AgentSessionWorkspaceDescriptor, root: URL) async -> AgentUnsentTextStore {
            let store = AgentUnsentTextStore()
            store.open(workspace.id) { WorkspaceSessionLocation(workspace, root: root) }
            await store.synchronize(workspace.id)
            return store
        }

        /// Changes a setting that build 73 does not know. Returns where it is saved.
        static func changeNewSetting(_ settings: GlobalSettingsStore) -> [String]? {
            settings.setFeatures([.history: !settings.optionalFeatures().isOn(.history)])
            return ["scalarPreferences", "features", OptionalFeature.history.rawValue]
        }
    }
#endif
