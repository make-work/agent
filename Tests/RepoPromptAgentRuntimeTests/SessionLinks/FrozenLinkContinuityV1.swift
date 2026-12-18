import Foundation
@testable import RepoPromptPersistence

/// Focused cab5c528e4ad fixture. No current intent, mutation, receipt or repository codecs.
/// Simulates the old loader, explicit Add before acknowledgment, and destination-wins import.
struct FrozenLinkContinuityV1 {
    struct Link: Codable {
        let observerSessionID: UUID
        let targetSessionID: UUID
        var sourceScopeID: UUID?
        var id: String {
            observerSessionID.uuidString + ":" + targetSessionID.uuidString
        }
    }

    struct Receipt: Codable {
        let operationID: UUID
        let revision: Int64
        let affectedIDs: [String]
        let replayed: Bool
    }

    private struct Document: Codable {
        let version: Int
        let links: [Link]
    }

    private struct Row: Codable {
        let kind: String
        let id: String
        let ownerID: String
        let anchorID: String
        let capabilities: [String]
        let payload: Data
        let terminal: Bool
        let revision: Int64
    }

    private enum Mutation: Codable { case put(Row, expectedRevision: Int64?) }
    private enum Failure: Error { case incompatible }
    private let db: SessionCatalogDatabase
    private var revisions: [String: Int64] = [:]
    private(set) var live = Set<String>()

    init(_ url: URL) throws {
        db = try SessionCatalogDatabase(url: url)
        guard try db.integer("PRAGMA user_version") == 1,
              try db.rows("SELECT profile FROM profile_state WHERE singleton=1", map: { try SessionCatalogDatabase.string($0) }).first == "temporary-overseer"
        else { throw Failure.incompatible }
        let rows = try db.rows("SELECT id,owner_id,anchor_id,payload,terminal,revision FROM continuity_rows WHERE kind='link'") {
            try (
                SessionCatalogDatabase.string($0),
                SessionCatalogDatabase.string($0, column: 1),
                SessionCatalogDatabase.string($0, column: 2),
                SessionCatalogDatabase.data($0, column: 3),
                SessionCatalogDatabase.integerValue($0, column: 4),
                SessionCatalogDatabase.integerValue($0, column: 5)
            )
        }
        for (id, owner, anchor, bytes, terminal, revision) in rows {
            guard let link = try? JSONDecoder().decode(Link.self, from: bytes), owner != anchor,
                  id == link.id, owner == link.observerSessionID.uuidString, anchor == link.targetSessionID.uuidString else { continue }
            revisions[id] = revision
            if terminal == 0 { live.insert(id) }
        }
    }

    func receipt(_ id: UUID) throws -> Receipt? {
        try db.rows("SELECT receipt FROM operations WHERE id=?", [.text(id.uuidString)]) {
            try JSONDecoder().decode(Receipt.self, from: SessionCatalogDatabase.data($0))
        }.first
    }

    mutating func activate(_ data: Data) throws {
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1 else { throw Failure.incompatible }
        for link in document.links where link.observerSessionID != link.targetSessionID {
            if try db.integer("SELECT 1 FROM continuity_rows WHERE kind='link' AND id=?", [.text(link.id)]) == nil {
                _ = try add(link)
            }
        }
    }

    /// Live management can succeed even when the old writer's expected absence conflicts.
    mutating func add(_ link: Link) throws -> Bool {
        live.insert(link.id)
        let expected = revisions[link.id]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let row = try Row(
            kind: "link",
            id: link.id,
            ownerID: link.observerSessionID.uuidString,
            anchorID: link.targetSessionID.uuidString,
            capabilities: [],
            payload: encoder.encode(link),
            terminal: false,
            revision: 0
        )
        let digest = try OverseerContinuityStore.digest(encoder.encode([Mutation.put(row, expectedRevision: expected)]))
        try db.execute("BEGIN IMMEDIATE")
        do {
            guard try db.integer("SELECT revision FROM continuity_rows WHERE kind='link' AND id=?", [.text(link.id)]) == expected,
                  try db.integer("SELECT 1 FROM deleted_sessions WHERE id IN (?,?)", [.text(row.ownerID), .text(row.anchorID)]) == nil
            else {
                try db.execute("ROLLBACK")
                return false
            }
            try db.execute("UPDATE profile_state SET revision=revision+1 WHERE singleton=1")
            guard let revision = try db.integer("SELECT revision FROM profile_state WHERE singleton=1") else { throw Failure.incompatible }
            try db.execute("INSERT INTO continuity_rows VALUES ('link',?,NULL,?,?,NULL,'[]',NULL,?,0,?) ON CONFLICT(kind,id) DO UPDATE SET payload=excluded.payload,terminal=0,revision=excluded.revision", [
                .text(link.id), .text(row.ownerID), .text(row.anchorID), .bytes(row.payload), .integer(revision)
            ])
            let receipt = Receipt(operationID: UUID(), revision: revision, affectedIDs: [link.id], replayed: false)
            try db.execute("INSERT INTO operations VALUES (?,?,?,?,?)", [.text(receipt.operationID.uuidString), .text("live-link-owner"), .text(digest), .integer(revision), .bytes(encoder.encode(receipt))])
            try db.execute("COMMIT")
            revisions[link.id] = revision
            return true
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }
}
