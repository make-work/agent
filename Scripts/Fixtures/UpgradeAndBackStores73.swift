import Foundation
import RepoPromptAgentRuntime
import RepoPromptSettingsCore

#if DEBUG
    /// Build 73's store calls for `UpgradeAndBackTests`. See `Scripts/upgrade_and_back.py`.
    @MainActor
    enum UpgradeAndBackStores {
        static let savesUnsentText = false

        static func rename(
            _ id: UUID, to name: String, in workspace: AgentSessionWorkspaceDescriptor, chats: AgentSessionDataService
        ) async throws {
            try await chats.renameAgentSession(id: id, to: name, for: workspace)
        }

        static func typeWithoutSending(
            _: AgentQueuedDraft, tab _: UUID, in _: AgentSessionWorkspaceDescriptor, root _: URL
        ) async {}

        static func unsentText(
            tabs _: [UUID], in _: AgentSessionWorkspaceDescriptor, root _: URL
        ) async -> [UUID: AgentQueuedDraft] {
            [:]
        }

        static func changeNewSetting(_: GlobalSettingsStore) -> [String]? {
            nil
        }
    }
#endif
