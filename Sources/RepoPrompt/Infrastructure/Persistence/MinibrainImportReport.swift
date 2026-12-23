import Foundation
import RepoPromptAgentRuntime
import RepoPromptPersistence
import RepoPromptShared

/// What one import copied and what it left behind. It is stored with the new profile and names no
/// location outside it.
struct MinibrainImportReport: Codable, Equatable {
    static let fileName = "import-report.json"

    struct Counts: Codable, Equatable {
        var workspaces = 0
        var conversations = 0
        var chats = 0
        var attachments = 0
        var oracleConversations = 0
        /// Conversations that stay readable but cannot continue, because their folder was not imported.
        var blockedConversations = 0
        var files = 0
        var bytes: Int64 = 0
    }

    struct Omission: Codable, Equatable {
        enum Reason: String, Codable {
            /// Permissions, tool configuration, device identity, provider state, caches and indexes.
            case notTransferred
            case unrecognized
            case unsupportedOrDamaged
            /// Listed by RepoPrompt CE, but the workspace or its conversations no longer exist.
            case unavailable
            case managedCheckout
            /// A conversation refers to a file in RepoPrompt CE's own folders that was not copied.
            case attachmentUnavailable
            case deletedOrUnlinked
        }

        let item: String
        let reason: Reason
    }

    /// Two conversations that were linked. This is history: it grants neither of them anything.
    struct Link: Codable, Equatable {
        struct End: Codable, Equatable {
            let sessionID: UUID
            let workspaceID: UUID
            let name: String
            /// What this end could do to the other one, for display.
            let formerAccess: String

            var url: URL? {
                AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspaceID, sessionID: sessionID)
            }
        }

        let first: End
        let second: End
        let lastActivity: Date?
    }

    var version = 1
    var transactionID: UUID
    var counts = Counts()
    var omissions: [Omission] = []
    var links: [Link] = []

    /// The report that belongs to `transactionID`, or nil when it is missing, damaged or another one's.
    static func load(from state: URL, transactionID: UUID) -> Self? {
        struct Header: Decodable { let version: Int }
        let tree = MinibrainSourceTree(root: state)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? tree.read(fileName), (try? decoder.decode(Header.self, from: data))?.version == Self(transactionID: transactionID).version,
              let report = try? decoder.decode(Self.self, from: data), report.transactionID == transactionID
        else { return nil }
        return report
    }

    /// Keeps a link only when both conversations were imported. `sessions` maps those to their owner.
    static func links(
        rows: [OverseerContinuityRow],
        activity: [(observer: UUID, target: UUID, at: Date)],
        sessions: [UUID: (workspaceID: UUID, name: String)]
    ) -> (links: [Link], ignored: Int) {
        let snapshot = AgentsMapSavedEdgeReader.read(rows: rows)
        var latest: [Set<UUID>: Date] = [:]
        for item in activity {
            let pair: Set = [item.observer, item.target]
            latest[pair] = max(latest[pair] ?? item.at, item.at)
        }
        let links = snapshot.edges.compactMap { edge -> Link? in
            guard let low = sessions[edge.lowSessionID], let high = sessions[edge.highSessionID] else { return nil }
            return Link(
                first: .init(
                    sessionID: edge.lowSessionID, workspaceID: low.workspaceID, name: low.name, formerAccess: edge.lowToHighLevel.rawValue
                ),
                second: .init(
                    sessionID: edge.highSessionID, workspaceID: high.workspaceID, name: high.name, formerAccess: edge.highToLowLevel.rawValue
                ),
                lastActivity: latest[[edge.lowSessionID, edge.highSessionID]]
            )
        }
        let unusable = snapshot.ignoredTerminalRowIDs.count + snapshot.ignoredUnknownOrInvalidRowIDs.count
        return (links, unusable + snapshot.edges.count - links.count)
    }
}
