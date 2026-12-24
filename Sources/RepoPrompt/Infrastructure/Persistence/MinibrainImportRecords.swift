import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// What each kind of record becomes in the new profile. Every result is decoded with the types that
/// will later read it. A required record this version cannot open stops the import, and an optional one
/// is left behind.
extension MinibrainImportRecordTransform {
    enum RecordFailure: Error, Equatable {
        case unreadable
        case unsupportedVersion(Int)
        /// The record names another owner than the one it was found under.
        case conflicting
    }

    // MARK: - Workspaces

    /// Drops folders for which `isForeignCheckout` holds and returns them.
    func importedWorkspace(
        _ document: DomainWorkspaceDocument, isForeignCheckout: (String) -> Bool
    ) throws -> (data: Data, removedFolders: [String]) {
        guard var workspace = try object(document.documentBytes) else { throw RecordFailure.unreadable }
        workspace.removeValue(forKey: "customStoragePath")
        let folders = workspace["repoPaths"] as? [String] ?? []
        var removed = folders.filter(isForeignCheckout)
        if !removed.isEmpty { workspace["repoPaths"] = folders.filter { !removed.contains($0) } }
        if let folder = workspace["customPath"] as? String, isForeignCheckout(folder) {
            workspace.removeValue(forKey: "customPath")
            if !removed.contains(folder) { removed.append(folder) }
        }
        let data = try json(rebase(workspace))
        guard (try? JSONDecoder().decode(WorkspaceModel.self, from: data))?.id == document.workspaceID else { throw RecordFailure.unreadable }
        return (data, removed)
    }

    static func workspaceIndex(_ workspaces: [(id: UUID, name: String, isSystem: Bool, isHidden: Bool)]) throws -> Data {
        try JSONSerialization.data(withJSONObject: workspaces.map {
            ["id": $0.id.uuidString, "name": $0.name, "isSystemWorkspace": $0.isSystem, "isHiddenInMenus": $0.isHidden] as [String: Any]
        }, options: .sortedKeys)
    }

    // MARK: - Conversations

    /// `blockedReason` applies to a conversation that ran in a folder this profile does not have. The
    /// stored marker refuses every send, so the conversation cannot continue somewhere else unnoticed.
    func importedSession(
        _ data: Data, id: UUID, workspaceID: UUID, workspaceLostFolders: Bool, blockedReason: String
    ) throws -> (data: Data, name: String, isBlocked: Bool) {
        guard var session = try object(data) else { throw RecordFailure.unreadable }
        try requireOwner(session, id: id, workspaceID: workspaceID)
        let version = session["serializationVersion"] as? Int ?? AgentSession.legacyUnversionedSerializationVersion
        guard version <= AgentSession.currentSerializationVersion else { throw RecordFailure.unsupportedVersion(version) }

        detachSession(&session, disabling: ["periodicIdleWakeEnabled"])
        for key in session.keys where key.hasPrefix("pendingHandoff") && key != Self.blockedKey {
            session.removeValue(forKey: key)
        }
        // A parent may steer its children, an owner may delete them, and all of these place a conversation
        // in somebody's tree. IDs stay the same, so those rights would come along.
        for key in ["parentSessionID", "createdByOverseerSessionID", "organizationalParentID", "ownedSubagentOf"] {
            session.removeValue(forKey: key)
        }
        for key in [
            "agentSessionLinkAutoWakeTargetSessionIDs", "periodicIdleWakeAllowsStandalone", "claudeWakeCompactionSpentConversation"
        ] {
            session.removeValue(forKey: key)
        }
        if workspaceLostFolders || (session["worktreeBindings"] as? [Any])?.isEmpty == false, !(session[Self.blockedKey] is String) {
            session[Self.blockedKey] = blockedReason
        }
        session["worktreeBindings"] = [Any]()
        // Keep the conversation's choice. Only a missing one gets this app's default. A damaged value, such as
        // "true" or 1, is nobody's choice, so its edits still need review.
        let autoEditEnabled: Bool = if let saved = session["autoEditEnabled"] {
            (saved as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
        } else {
            AgentSessionAutoEditPreference.appDefault()
        }
        session["autoEditEnabled"] = autoEditEnabled
        session[AgentSession.CodingKeys.autoEditSettled.rawValue] = true
        session = try rebaseManagedAttachments(in: rebase(session))
        if let queue = session["pendingComposerQueueRecovery"] as? [[String: Any]] {
            session["pendingComposerQueueRecovery"] = try queue.map(rebaseAttachments)
        }
        let result = try json(session)
        guard let decoded = try? JSONDecoder().decode(AgentSession.self, from: result), decoded.id == id else { throw RecordFailure.unreadable }
        return (result, decoded.name, session[Self.blockedKey] is String)
    }

    private static let blockedKey = AgentSession.CodingKeys.pendingHandoffExecutionLocationFailure.rawValue

    func importedChat(_ data: Data, id: UUID, workspaceID: UUID) throws -> Data {
        guard var chat = try object(data) else { throw RecordFailure.unreadable }
        try requireOwner(chat, id: id, workspaceID: workspaceID)
        // Permission to run, and turns that were still waiting for an answer.
        chat.removeValue(forKey: "oracleExecutionAuthority")
        chat.removeValue(forKey: "pendingStandaloneOracleTurnIDs")
        let result = try json(rebase(chat))
        guard (try? JSONDecoder().decode(ChatSession.self, from: result))?.id == id else { throw RecordFailure.unreadable }
        return result
    }

    /// A grouped conversation without the provider conversations its members could resume.
    func detachedOracleGroup(_ data: Data) throws -> Data {
        guard var group = try object(data), let members = group["members"] as? [[String: Any]] else { throw RecordFailure.unreadable }
        group["members"] = members.map { member in member.filter { $0.key != "providerConversationID" } }
        let result = try json(group)
        guard (try? JSONDecoder().decode(OracleGroupDocument.self, from: result)) != nil else { throw RecordFailure.unreadable }
        return result
    }

    // MARK: - Presentation

    /// Whether this version can read an optional record. One it cannot read is left behind.
    static func canImport(_ data: Data, as content: MinibrainImportPlan.File.Content) -> Bool {
        do {
            switch content {
            case .windows: _ = try importedWindows(data, workspaceIDs: [])
            case .settings: _ = try importedSettings(data, workspaceIDs: [])
            default: _ = try JSONSerialization.jsonObject(with: data)
            }
            return true
        } catch { return false }
    }

    /// Windows of workspaces that were imported. Whether a window serves tools is not carried over.
    static func importedWindows(_ data: Data, workspaceIDs: Set<UUID>) throws -> Data {
        guard var snapshot = try? JSONDecoder().decode(WindowSessionSnapshot.self, from: data) else { throw RecordFailure.unreadable }
        guard snapshot.version <= WindowSessionSnapshotBuilder.currentVersion else { throw RecordFailure.unsupportedVersion(snapshot.version) }
        snapshot.windows = snapshot.windows.filter { $0.workspaceID.map(workspaceIDs.contains) == true }.map { window in
            var window = window
            window.mcpToolsEnabled = nil
            return window
        }
        return try JSONEncoder().encode(snapshot)
    }

    /// Groups that `importedSettings` drops, as the user sees them.
    static let excludedSettings = ["chat", "models", "providers", "automation (agents, tools and context building)", "diagnostics"]

    /// Appearance and prompt content only. Models, providers, tools, automation and every setting that
    /// lets something act without asking keep this product's defaults.
    static func importedSettings(_ data: Data, workspaceIDs: Set<UUID>) throws -> Data {
        struct Header: Decodable {
            let schemaVersion: Int
            let schemaLineage: String?
        }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { throw RecordFailure.unreadable }
        guard !GlobalSettingsFileStore.shouldPreserveWithoutLoading(schemaVersion: header.schemaVersion, schemaLineage: header.schemaLineage) else {
            throw RecordFailure.unsupportedVersion(header.schemaVersion)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let source = try? decoder.decode(GlobalSettingsDocument.self, from: data) else { throw RecordFailure.unreadable }

        var preferences = GlobalScalarPreferences()
        preferences.ui = source.scalarPreferences?.ui
        preferences.promptPackaging = source.scalarPreferences?.promptPackaging
        preferences.fileSystem = source.scalarPreferences?.fileSystem
        preferences.notifications = source.scalarPreferences?.notifications
        preferences.notifications?.approveFromNotifications = nil
        preferences.notifications?.answerFromNotifications = nil
        preferences.notifications?.replyFromCompletion = nil
        let result = GlobalSettingsDocument(
            updatedAt: source.updatedAt,
            copySettings: source.copySettings.filter { workspaceIDs.contains($0.key) },
            scalarPreferences: preferences
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(result)
    }

    // MARK: - Helpers

    private func object(_ data: Data) throws -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func requireOwner(_ record: [String: Any], id: UUID, workspaceID: UUID) throws {
        guard (record["id"] as? String).flatMap(UUID.init) == id else { throw RecordFailure.conflicting }
        // Older records name no workspace.
        if let owner = record["workspaceID"] as? String, UUID(uuidString: owner) != workspaceID { throw RecordFailure.conflicting }
    }
}
