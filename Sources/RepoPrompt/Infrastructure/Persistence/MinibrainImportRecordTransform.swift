import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Rewrites one captured record so that it belongs to another profile. It changes only references
/// this app owns, never message text, prompts, tool output or repository paths. The debug seeder and
/// the importer share it.
struct MinibrainImportRecordTransform {
    /// Handles to provider processes and conversations, and state of a run that cannot continue here.
    static let detachedSessionKeys = [
        "providerSessionID", "providerCleanupHandle", "codexConversationID", "codexWindowResumeThreadID", "codexRolloutPath",
        "codexInstructionMode", "codexMcpSessionKey", "delegationScopeID", "lastRunState", "selfCompactState"
    ]
    static let disabledSessionKeys = ["autoWakeOnOversightUpdates", "routineWakeIntervalEnabled", "periodicIdleWakeEnabled"]
    private static let ownedReferenceKeys: Set<String> = [
        "fileURL", "customStoragePath", "workspaceFileURL", "agentSessionFileURL", "chatSessionFileURL"
    ]

    private let workspaceRoot: [String]
    /// What an import copies. Nil for the debug seeder, which keeps every reference it does not manage.
    let attachments: MinibrainImportAttachments?
    /// Keyed by directory path. A record costs its own path depth, however many workspaces there are.
    private let destinations: [String: URL]

    /// Where two mappings name the same source, the first one wins.
    init(mappings: [(URL, URL)] = [], workspaceRoot: URL, attachments: MinibrainImportAttachments? = nil) {
        self.workspaceRoot = workspaceRoot.standardizedFileURL.pathComponents
        self.attachments = attachments
        destinations = Dictionary(mappings.map { ($0.0.standardizedFileURL.path, $0.1) }, uniquingKeysWith: { first, _ in first })
    }

    func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
    }

    // MARK: - References

    /// The new location of `url`, or nil when no mapped directory contains it.
    func destination(of url: URL) -> URL? {
        mapping(containing: url)?.target
    }

    private func mapping(containing url: URL) -> (source: URL, directory: URL, target: URL)? {
        var source = url.standardizedFileURL
        var suffix: [String] = []
        while true {
            if let directory = destinations[source.path] {
                return (source, directory, suffix.reversed().reduce(directory) { $0.appendingPathComponent($1) })
            }
            guard source.pathComponents.count > 1 else { return nil }
            suffix.append(source.lastPathComponent)
            source.deleteLastPathComponent()
        }
    }

    /// Rewrites the references at the top level of a record.
    func rebase(_ record: [String: Any]) -> [String: Any] {
        var result = record
        for key in Self.ownedReferenceKeys {
            result[key] = record[key].map(rebased)
        }
        return result
    }

    private func rebased(_ value: Any) -> Any {
        if let array = value as? [Any] { return array.map(rebased) }
        guard let string = value as? String, let url = URL(string: string), url.isFileURL else { return value }
        return destination(of: url)?.absoluteString ?? value
    }

    // MARK: - Sessions

    func detachSession(_ session: inout [String: Any], disabling: [String] = MinibrainImportRecordTransform.disabledSessionKeys) {
        if session.keys.contains("subscriptionAccountBinding") {
            session["subscriptionAccountBinding"] = AgentSessionSubscriptionBinding.detachedSnapshotValue
        }
        for key in Self.detachedSessionKeys {
            session.removeValue(forKey: key)
        }
        for key in disabling {
            session[key] = false
        }
        session["worktreeMergeOperations"] = [Any]()
    }

    /// Walk only Agent session schema carriers. Text, tool payloads, tagged repository
    /// files, remote URLs and external local attachments are never rewritten.
    func rebaseManagedAttachments(in document: [String: Any]) throws -> [String: Any] {
        var copy = document
        if let items = document["items"] as? [[String: Any]] { copy["items"] = try items.map(rebaseAttachments) }
        if var transcript = document["transcript"] as? [String: Any], let turns = transcript["turns"] as? [[String: Any]] {
            transcript["turns"] = try turns.map { turn -> [String: Any] in
                var result = turn
                if let request = turn["request"] as? [String: Any] { result["request"] = try rebaseAttachments(in: request) }
                if let spans = turn["responseSpans"] as? [[String: Any]] {
                    result["responseSpans"] = try spans.map { span -> [String: Any] in
                        var result = span
                        if let activities = span["activities"] as? [[String: Any]] {
                            result["activities"] = try activities.map(rebaseAttachments)
                        }
                        return result
                    }
                }
                return result
            }
            copy["transcript"] = transcript
        }
        return copy
    }

    func rebaseAttachments(in record: [String: Any]) throws -> [String: Any] {
        guard let values = record["attachments"] as? [[String: Any]] else { return record }
        var copy = record
        copy["attachments"] = try values.map { value -> [String: Any] in
            let attachment = try JSONDecoder().decode(AgentFileAttachment.self, from: json(value))
            guard let target = target(of: attachment) else { return value }
            var copy = value
            // Re-encode only the typed source field; preserve all other/unknown fields.
            copy["source"] = try JSONSerialization.jsonObject(
                with: JSONEncoder().encode(AgentAttachmentSource.localFile(path: target.standardizedFileURL.path))
            )
            return copy
        }
        return copy
    }

    /// Where an attachment is from now on, or nil to leave its reference alone.
    private func target(of attachment: AgentFileAttachment) -> URL? {
        guard let attachments else {
            guard case let .localFile(path) = attachment.source, path.hasPrefix("/"),
                  let mapping = mapping(containing: URL(fileURLWithPath: path)),
                  mapping.directory.standardizedFileURL.pathComponents.starts(with: workspaceRoot),
                  mapping.target.standardizedFileURL.path
                  .hasPrefix(AgentAttachmentStore.managedStorageRootURL(for: mapping.directory).standardizedFileURL.path + "/")
            else { return nil }
            return mapping.target
        }
        let url: URL? = switch attachment.source {
        case let .localFile(path): path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil
        case let .url(text): URL(string: text).flatMap { $0.isFileURL ? $0 : nil }
        }
        // The user's own files keep their place, but a link to the old profile is followed.
        guard let url, let source = [url, attachments.plan.resolved(url)].first(where: attachments.isFromProfile) else { return nil }
        return attachments.location(of: attachment, from: source, to: destination(of: source))
    }
}
