import Darwin
import Foundation

/// Canonical sorted UUID pair key for per-pair automatic turn usage (`sessionA < sessionB`).
package struct OverseerTurnUsagePair: Hashable {
    package let sessionA: UUID
    package let sessionB: UUID

    package init?(_ first: UUID, _ second: UUID) {
        guard first != second else { return nil }
        if first.uuidString < second.uuidString {
            sessionA = first
            sessionB = second
        } else {
            sessionA = second
            sessionB = first
        }
    }

    package var sessionAString: String {
        sessionA.uuidString
    }

    package var sessionBString: String {
        sessionB.uuidString
    }
}

package struct OverseerTurnUsageRecord: Equatable {
    package let pair: OverseerTurnUsagePair
    package let used: Int
    package let revision: Int64

    package init(pair: OverseerTurnUsagePair, used: Int, revision: Int64) {
        self.pair = pair
        self.used = used
        self.revision = revision
    }
}

package enum OverseerTurnSpendOutcome: Equatable {
    case debited(OverseerTurnUsageRecord)
    case exhausted(OverseerTurnUsageRecord)
}

package enum OverseerTurnResumeOutcome: Equatable {
    case resumed(OverseerTurnUsageRecord)
    case stale(current: OverseerTurnUsageRecord?)
}

package enum OverseerTurnUsageError: Error, Equatable {
    case incompatibleSchema
    case invalidCount
    case deletedSession
}

extension OverseerContinuityStore {
    private enum TurnUsageSchemaState {
        case absent
        case compatible
        case incompatible
    }

    private static let turnUsageTableName = "link_turn_usage_v1"
    private static let turnUsageSecondEndpointIndexName = "link_turn_usage_v1_session_b"

    private static let turnUsageCreateStatements = [
        "CREATE TABLE \(turnUsageTableName) (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
        "CREATE INDEX \(turnUsageSecondEndpointIndexName) ON \(turnUsageTableName)(session_b)"
    ]

    /// Creates `link_turn_usage_v1` and its second-endpoint index transactionally during enablement
    /// or enabled startup without touching `continuity_rows`, `operations`, or `user_version`.
    /// Rejects incompatible existing shapes without replacing the table.
    package func ensureTurnUsageTable() throws {
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        let db = try connection()
        try transaction(db) {
            try ensureCompatibleTurnUsageTable(in: db)
        }
    }

    /// Indexed point reads for visible or pending pairs. Never creates the database file, table,
    /// or missing pair rows.
    package func readTurnUsage(pairs: [OverseerTurnUsagePair]) throws -> [OverseerTurnUsageRecord] {
        guard !pairs.isEmpty else { return [] }
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return []
        }
        try validateExistingReadOnlyFile()
        let db = try SessionCatalogDatabase(url: databaseURL, readOnly: true)
        try db.execute("PRAGMA busy_timeout = 250")
        try db.execute("BEGIN")
        defer { try? db.execute("ROLLBACK") }
        let version = try Int(db.integer("PRAGMA user_version") ?? 0)
        guard version == 1 else { throw OverseerContinuityError.incompatibleSchema(version) }
        guard try db.rows("SELECT profile FROM profile_state WHERE singleton=1", map: { try SessionCatalogDatabase.string($0) }).first == profile else {
            throw OverseerContinuityError.profileMismatch
        }
        switch try inspectTurnUsageSchema(in: db) {
        case .absent:
            return []
        case .incompatible:
            throw OverseerTurnUsageError.incompatibleSchema
        case .compatible:
            break
        }
        var seen = Set<OverseerTurnUsagePair>()
        var records: [OverseerTurnUsageRecord] = []
        for pair in pairs where seen.insert(pair).inserted {
            if let row = try readUsageRow(pair: pair, in: db) {
                records.append(row)
            }
        }
        return records
    }

    /// Atomically debits one automatic turn for `pair` if `used < limit`.
    /// Never creates missing storage or `link_turn_usage_v1` — table creation is restricted to
    /// enablement and enabled startup (`ensureTurnUsageTable`).
    /// Does not advance `profile_state.revision` or append an `operations` receipt.
    package func spendTurn(pair: OverseerTurnUsagePair, limit: Int) throws -> OverseerTurnSpendOutcome {
        guard limit > 0, let limit64 = Int64(exactly: limit) else {
            throw OverseerContinuityError.invalidTransition
        }
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw OverseerTurnUsageError.incompatibleSchema
        }
        let db = try connection()
        return try transaction(db) {
            guard try inspectTurnUsageSchema(in: db) == .compatible else {
                throw OverseerTurnUsageError.incompatibleSchema
            }
            try requireNeitherEndpointDeleted(pair: pair, in: db)
            if let current = try readUsageRow(pair: pair, in: db) {
                guard Int64(current.used) < limit64 else {
                    return .exhausted(current)
                }
                try db.execute(
                    "UPDATE \(Self.turnUsageTableName) SET used = used + 1, revision = revision + 1 WHERE session_a = ? AND session_b = ? AND used < ?",
                    [.text(pair.sessionAString), .text(pair.sessionBString), .integer(limit64)]
                )
                guard try db.integer("SELECT changes()") == 1 else {
                    if let refreshed = try readUsageRow(pair: pair, in: db) {
                        return .exhausted(refreshed)
                    }
                    throw OverseerTurnUsageError.invalidCount
                }
                return .debited(OverseerTurnUsageRecord(
                    pair: pair,
                    used: current.used + 1,
                    revision: current.revision + 1
                ))
            }
            try db.execute(
                "INSERT INTO \(Self.turnUsageTableName)(session_a, session_b, used, revision) VALUES (?, ?, 1, 1)",
                [.text(pair.sessionAString), .text(pair.sessionBString)]
            )
            return .debited(OverseerTurnUsageRecord(pair: pair, used: 1, revision: 1))
        }
    }

    /// Resets every nonzero usage row touching `sessionID` using two separate indexed endpoint
    /// predicates in a single transaction, bumping each modified row's revision.
    package func resetTurnUsage(forSession sessionID: UUID) throws -> [OverseerTurnUsageRecord] {
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return []
        }
        let db = try connection()
        let endpoint = sessionID.uuidString
        return try transaction(db) {
            switch try inspectTurnUsageSchema(in: db) {
            case .absent:
                return []
            case .incompatible:
                throw OverseerTurnUsageError.incompatibleSchema
            case .compatible:
                break
            }
            let leadingRows = try readNonZeroRows(
                sql: "SELECT session_a, session_b, used, revision FROM \(Self.turnUsageTableName) WHERE session_a = ? AND used > 0",
                endpoint: endpoint,
                in: db
            )
            if !leadingRows.isEmpty {
                try db.execute(
                    "UPDATE \(Self.turnUsageTableName) SET used = 0, revision = revision + 1 WHERE session_a = ? AND used > 0",
                    [.text(endpoint)]
                )
            }
            let trailingRows = try readNonZeroRows(
                sql: "SELECT session_a, session_b, used, revision FROM \(Self.turnUsageTableName) WHERE session_b = ? AND used > 0",
                endpoint: endpoint,
                in: db
            )
            if !trailingRows.isEmpty {
                try db.execute(
                    "UPDATE \(Self.turnUsageTableName) SET used = 0, revision = revision + 1 WHERE session_b = ? AND used > 0",
                    [.text(endpoint)]
                )
            }
            return (leadingRows + trailingRows).map { row in
                OverseerTurnUsageRecord(pair: row.pair, used: 0, revision: row.revision + 1)
            }
        }
    }

    /// Compare-and-swap reset for one held pair. Compares the current pair, displayed revision,
    /// and held count (`used >= limit`) before resetting just that pair and bumping its revision.
    package func resumeTurnUsage(
        pair: OverseerTurnUsagePair,
        expectedRevision: Int64,
        expectedUsed: Int,
        limit: Int
    ) throws -> OverseerTurnResumeOutcome {
        guard limit > 0, expectedRevision >= 0, expectedUsed >= 0 else {
            return .stale(current: nil)
        }
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            return .stale(current: nil)
        }
        let db = try connection()
        return try transaction(db) {
            switch try inspectTurnUsageSchema(in: db) {
            case .absent:
                return .stale(current: nil)
            case .incompatible:
                throw OverseerTurnUsageError.incompatibleSchema
            case .compatible:
                break
            }
            try requireNeitherEndpointDeleted(pair: pair, in: db)
            guard let current = try readUsageRow(pair: pair, in: db) else {
                return .stale(current: nil)
            }
            guard current.revision == expectedRevision,
                  current.used == expectedUsed,
                  current.used >= limit
            else {
                return .stale(current: current)
            }
            try db.execute(
                "UPDATE \(Self.turnUsageTableName) SET used = 0, revision = revision + 1 WHERE session_a = ? AND session_b = ? AND revision = ? AND used = ?",
                [
                    .text(pair.sessionAString),
                    .text(pair.sessionBString),
                    .integer(expectedRevision),
                    .integer(Int64(expectedUsed))
                ]
            )
            guard try db.integer("SELECT changes()") == 1 else {
                return try .stale(current: readUsageRow(pair: pair, in: db))
            }
            return .resumed(OverseerTurnUsageRecord(
                pair: pair,
                used: 0,
                revision: current.revision + 1
            ))
        }
    }

    /// Called inside the existing session-deletion transaction. Cleans up usage rows by endpoint
    /// only when a compatible usage table already exists — never creates or migrates storage.
    func deleteTurnUsageIfCompatibleTableExists(forSession id: String, in db: SessionCatalogDatabase) throws {
        guard try inspectTurnUsageSchema(in: db) == .compatible else { return }
        try db.execute("DELETE FROM \(Self.turnUsageTableName) WHERE session_a = ?", [.text(id)])
        try db.execute("DELETE FROM \(Self.turnUsageTableName) WHERE session_b = ?", [.text(id)])
    }

    #if DEBUG
        /// Test-only: inspects `EXPLAIN QUERY PLAN` for both indexed reset predicates.
        package func test_turnUsageResetQueryPlans(forSession sessionID: UUID) throws -> (leading: [String], trailing: [String]) {
            try acquireAccess()
            defer { Self.accessLock.unlock() }
            let db = try connection()
            guard try inspectTurnUsageSchema(in: db) == .compatible else {
                throw OverseerTurnUsageError.incompatibleSchema
            }
            let endpoint = sessionID.uuidString
            let leading = try db.rows(
                "EXPLAIN QUERY PLAN UPDATE \(Self.turnUsageTableName) SET used = 0, revision = revision + 1 WHERE session_a = ? AND used > 0",
                [.text(endpoint)]
            ) { try SessionCatalogDatabase.string($0, column: 3) }
            let trailing = try db.rows(
                "EXPLAIN QUERY PLAN UPDATE \(Self.turnUsageTableName) SET used = 0, revision = revision + 1 WHERE session_b = ? AND used > 0",
                [.text(endpoint)]
            ) { try SessionCatalogDatabase.string($0, column: 3) }
            return (leading, trailing)
        }

        /// Test-only: reports whether `link_turn_usage_v1` exists in `sqlite_master` without creating anything.
        package func test_turnUsageTableExists() throws -> Bool {
            try acquireAccess()
            defer { Self.accessLock.unlock() }
            guard FileManager.default.fileExists(atPath: databaseURL.path) else { return false }
            let db = try SessionCatalogDatabase(url: databaseURL, readOnly: true)
            return try db.integer("SELECT 1 FROM sqlite_master WHERE name = ?", [.text(Self.turnUsageTableName)]) != nil
        }
    #endif

    // MARK: - Private helpers

    private func validateExistingReadOnlyFile() throws {
        guard databaseURL.isFileURL, !profile.isEmpty else { throw OverseerContinuityError.unsafeLocation }
        let attributes = try FileManager.default.attributesOfItem(atPath: databaseURL.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o077 == 0,
              (attributes[.referenceCount] as? NSNumber)?.intValue == 1
        else { throw OverseerContinuityError.unsafeLocation }
        let handle = try FileHandle(forReadingFrom: databaseURL)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 100) ?? Data()
        guard header.count == 100, header.prefix(16) == Data("SQLite format 3\0".utf8) else {
            throw OverseerContinuityError.invalidRecord
        }
        guard header[18] != 2 else { throw OverseerContinuityError.unsupportedEngineSettings }
    }

    private func ensureCompatibleTurnUsageTable(in db: SessionCatalogDatabase) throws {
        switch try inspectTurnUsageSchema(in: db) {
        case .compatible:
            return
        case .incompatible:
            throw OverseerTurnUsageError.incompatibleSchema
        case .absent:
            for statement in Self.turnUsageCreateStatements {
                try db.execute(statement)
            }
        }
    }

    private func inspectTurnUsageSchema(in db: SessionCatalogDatabase) throws -> TurnUsageSchemaState {
        let masterRows = try db.rows(
            "SELECT type, COALESCE(sql, '') FROM sqlite_master WHERE name = ?",
            [.text(Self.turnUsageTableName)]
        ) { row in
            try (
                type: SessionCatalogDatabase.string(row, column: 0),
                sql: SessionCatalogDatabase.string(row, column: 1)
            )
        }
        guard let master = masterRows.first else {
            return .absent
        }
        guard master.type == "table" else {
            return .incompatible
        }
        // Require SQLite STRICT table semantics and all three CHECK constraints (`used >= 0`,
        // `revision >= 0`, `session_a < session_b`).
        let strictFlags = try db.rows("PRAGMA table_list(\(Self.turnUsageTableName))") { row in
            SessionCatalogDatabase.integerValue(row, column: 5)
        }
        guard strictFlags.first == 1 else {
            return .incompatible
        }
        let normalizedSQL = master.sql
            .lowercased()
            .filter { !$0.isWhitespace }
        guard normalizedSQL.contains("check(used>=0)"),
              normalizedSQL.contains("check(revision>=0)"),
              normalizedSQL.contains("check(session_a<session_b)")
        else {
            return .incompatible
        }
        struct ColumnSpec: Equatable {
            let name: String
            let type: String
            let notNull: Bool
            let pk: Int64
        }
        let columns = try db.rows("PRAGMA table_info(\(Self.turnUsageTableName))") { row in
            try ColumnSpec(
                name: SessionCatalogDatabase.string(row, column: 1),
                type: SessionCatalogDatabase.string(row, column: 2).uppercased(),
                notNull: SessionCatalogDatabase.integerValue(row, column: 3) != 0,
                pk: SessionCatalogDatabase.integerValue(row, column: 5)
            )
        }
        let expected: [ColumnSpec] = [
            ColumnSpec(name: "session_a", type: "TEXT", notNull: true, pk: 1),
            ColumnSpec(name: "session_b", type: "TEXT", notNull: true, pk: 2),
            ColumnSpec(name: "used", type: "INTEGER", notNull: true, pk: 0),
            ColumnSpec(name: "revision", type: "INTEGER", notNull: true, pk: 0)
        ]
        guard columns == expected else {
            return .incompatible
        }
        let indexes = try db.rows("PRAGMA index_list(\(Self.turnUsageTableName))") { row in
            try (
                name: SessionCatalogDatabase.string(row, column: 1),
                partial: SessionCatalogDatabase.integerValue(row, column: 4) != 0
            )
        }
        var hasSecondEndpointIndex = false
        for index in indexes where !index.partial {
            // Quote index identifier defensively; validate it leads with `session_b`.
            let quoted = index.name.replacingOccurrences(of: "\"", with: "\"\"")
            let indexedColumns = try db.rows("PRAGMA index_info(\"\(quoted)\")") { row in
                try SessionCatalogDatabase.string(row, column: 2)
            }
            if indexedColumns.first == "session_b" {
                hasSecondEndpointIndex = true
                break
            }
        }
        return hasSecondEndpointIndex ? .compatible : .incompatible
    }

    private func requireNeitherEndpointDeleted(pair: OverseerTurnUsagePair, in db: SessionCatalogDatabase) throws {
        for endpoint in [pair.sessionAString, pair.sessionBString] {
            if try db.integer("SELECT 1 FROM deleted_sessions WHERE id = ?", [.text(endpoint)]) != nil {
                throw OverseerTurnUsageError.deletedSession
            }
        }
    }

    private func readUsageRow(pair: OverseerTurnUsagePair, in db: SessionCatalogDatabase) throws -> OverseerTurnUsageRecord? {
        let rows = try db.rows(
            "SELECT used, revision FROM \(Self.turnUsageTableName) WHERE session_a = ? AND session_b = ?",
            [.text(pair.sessionAString), .text(pair.sessionBString)]
        ) { row -> (Int64, Int64) in
            (
                SessionCatalogDatabase.integerValue(row, column: 0),
                SessionCatalogDatabase.integerValue(row, column: 1)
            )
        }
        guard let (used64, revision) = rows.first else { return nil }
        guard used64 >= 0, revision >= 0, let used = Int(exactly: used64) else {
            throw OverseerTurnUsageError.invalidCount
        }
        return OverseerTurnUsageRecord(pair: pair, used: used, revision: revision)
    }

    private func readNonZeroRows(
        sql: String,
        endpoint: String,
        in db: SessionCatalogDatabase
    ) throws -> [OverseerTurnUsageRecord] {
        try db.rows(sql, [.text(endpoint)]) { row in
            let rawA = try SessionCatalogDatabase.string(row, column: 0)
            let rawB = try SessionCatalogDatabase.string(row, column: 1)
            let used64 = SessionCatalogDatabase.integerValue(row, column: 2)
            let revision = SessionCatalogDatabase.integerValue(row, column: 3)
            guard let idA = UUID(uuidString: rawA),
                  let idB = UUID(uuidString: rawB),
                  let pair = OverseerTurnUsagePair(idA, idB),
                  pair.sessionAString == rawA,
                  pair.sessionBString == rawB,
                  used64 >= 0,
                  revision >= 0,
                  let used = Int(exactly: used64)
            else {
                throw OverseerTurnUsageError.invalidCount
            }
            return OverseerTurnUsageRecord(pair: pair, used: used, revision: revision)
        }
    }
}
