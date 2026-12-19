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
    case storageUnavailable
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
    /// or missing pair rows. Fails closed with `.storageUnavailable` if storage or
    /// `link_turn_usage_v1` has not been bootstrapped yet.
    package func readTurnUsage(pairs: [OverseerTurnUsagePair]) throws -> [OverseerTurnUsageRecord] {
        guard !pairs.isEmpty else { return [] }
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw OverseerTurnUsageError.storageUnavailable
        }
        try validateExistingReadOnlyFile()
        let db = try SessionCatalogDatabase(url: databaseURL, readOnly: true)
        try db.execute("PRAGMA busy_timeout = 250")
        try db.execute("BEGIN")
        defer { try? db.execute("ROLLBACK") }
        let version = try Int(db.integer("PRAGMA user_version") ?? 0)
        guard version == 1 else {
            if version == 0 { throw OverseerTurnUsageError.storageUnavailable }
            throw OverseerContinuityError.incompatibleSchema(version)
        }
        guard try db.rows("SELECT profile FROM profile_state WHERE singleton=1", map: { try SessionCatalogDatabase.string($0) }).first == profile else {
            throw OverseerContinuityError.profileMismatch
        }
        switch try inspectTurnUsageSchema(in: db) {
        case .absent:
            throw OverseerTurnUsageError.storageUnavailable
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
    /// Never creates missing storage, bootstraps an uninitialized/zero-byte DB, or creates
    /// `link_turn_usage_v1` — creation is restricted strictly to `ensureTurnUsageTable()`.
    /// Does not advance `profile_state.revision` or append an `operations` receipt.
    package func spendTurn(pair: OverseerTurnUsagePair, limit: Int) throws -> OverseerTurnSpendOutcome {
        guard limit > 0, let limit64 = Int64(exactly: limit) else {
            throw OverseerContinuityError.invalidTransition
        }
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        let db = try existingTurnUsageConnection()
        return try transaction(db) {
            switch try inspectTurnUsageSchema(in: db) {
            case .absent:
                throw OverseerTurnUsageError.storageUnavailable
            case .incompatible:
                throw OverseerTurnUsageError.incompatibleSchema
            case .compatible:
                break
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
            guard try db.integer("SELECT changes()") == 1 else {
                throw OverseerTurnUsageError.incompatibleSchema
            }
            return .debited(OverseerTurnUsageRecord(pair: pair, used: 1, revision: 1))
        }
    }

    /// Resets every nonzero usage row touching `sessionID` using two separate indexed endpoint
    /// predicates in a single transaction, bumping each modified row's revision.
    /// Fails closed with `.storageUnavailable` if storage or `link_turn_usage_v1` is absent.
    package func resetTurnUsage(forSession sessionID: UUID) throws -> [OverseerTurnUsageRecord] {
        try acquireAccess()
        defer { Self.accessLock.unlock() }
        let db = try existingTurnUsageConnection()
        let endpoint = sessionID.uuidString
        return try transaction(db) {
            switch try inspectTurnUsageSchema(in: db) {
            case .absent:
                throw OverseerTurnUsageError.storageUnavailable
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
    /// Fails closed with `.storageUnavailable` if storage or `link_turn_usage_v1` is absent.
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
        let db = try existingTurnUsageConnection()
        return try transaction(db) {
            switch try inspectTurnUsageSchema(in: db) {
            case .absent:
                throw OverseerTurnUsageError.storageUnavailable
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
        try validateLocation(createParentIfMissing: false)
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

    /// Opens an already-initialized continuity database read-write WITHOUT `SQLITE_OPEN_CREATE`
    /// and WITHOUT bootstrapping a zero-byte or `user_version == 0` file.
    private func existingTurnUsageConnection() throws -> SessionCatalogDatabase {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            throw OverseerTurnUsageError.storageUnavailable
        }
        try validateExistingReadOnlyFile()
        let db = try SessionCatalogDatabase(url: databaseURL, readOnly: false, createIfMissing: false)
        let version = try Int(db.integer("PRAGMA user_version") ?? 0)
        guard version == 1 else {
            if version == 0 { throw OverseerTurnUsageError.storageUnavailable }
            throw OverseerContinuityError.incompatibleSchema(version)
        }
        guard try db.rows("SELECT profile FROM profile_state WHERE singleton=1", map: { try SessionCatalogDatabase.string($0) }).first == profile else {
            throw OverseerContinuityError.profileMismatch
        }
        try db.execute("PRAGMA busy_timeout = 250")
        let journal = try db.rows("PRAGMA journal_mode = DELETE") { try SessionCatalogDatabase.string($0) }.first
        try db.execute("PRAGMA synchronous = EXTRA")
        try db.execute("PRAGMA fullfsync = ON")
        try db.execute("PRAGMA foreign_keys = ON")
        try db.execute("PRAGMA trusted_schema = OFF")
        guard journal == "delete", try db.integer("PRAGMA synchronous") == 3,
              try db.integer("PRAGMA fullfsync") == 1, try db.integer("PRAGMA foreign_keys") == 1,
              try db.rows("PRAGMA locking_mode", map: { try SessionCatalogDatabase.string($0) }).first == "normal"
        else {
            throw OverseerContinuityError.unsupportedEngineSettings
        }
        return db
    }

    private static let canonicalTurnUsageDDLTokens: [String] = [
        "create", "table", turnUsageTableName, "(",
        "session_a", "text", "not", "null", ",",
        "session_b", "text", "not", "null", ",",
        "used", "integer", "not", "null", "check", "(", "used", ">=", "0", ")", ",",
        "revision", "integer", "not", "null", "check", "(", "revision", ">=", "0", ")", ",",
        "primary", "key", "(", "session_a", ",", "session_b", ")", ",",
        "check", "(", "session_a", "<", "session_b", ")",
        ")", "strict"
    ]

    /// Tokenizes comment-stripped SQL DDL strictly for canonical equality comparison.
    /// Rejects string literals, quoted identifiers, unclosed comments, or unexpected punctuation so
    /// quoted fake CHECK text, extra UNIQUE / ON CONFLICT clauses, or non-BINARY collations cannot
    /// masquerade as the canonical `link_turn_usage_v1` schema.
    private static func canonicalDDLTokens(_ sql: String) -> [String]? {
        let chars = Array(sql)
        var tokens: [String] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            if c == "-", i + 1 < chars.count, chars[i + 1] == "-" {
                i += 2
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                var closed = false
                while i + 1 < chars.count {
                    if chars[i] == "*", chars[i + 1] == "/" {
                        i += 2
                        closed = true
                        break
                    }
                    i += 1
                }
                guard closed else { return nil }
                continue
            }
            if c == "(" || c == ")" || c == "," || c == "<" {
                tokens.append(String(c))
                i += 1
                continue
            }
            if c == ">", i + 1 < chars.count, chars[i + 1] == "=" {
                tokens.append(">=")
                i += 2
                continue
            }
            if c.isLetter || c.isNumber || c == "_" {
                var word = ""
                while i < chars.count, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" {
                    word.append(chars[i])
                    i += 1
                }
                tokens.append(word.lowercased())
                continue
            }
            // Reject quotes, semicolons, or any other punctuation not present in the canonical DDL.
            return nil
        }
        return tokens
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
        // Require SQLite STRICT table semantics and exact canonical table DDL (no extra UNIQUE /
        // ON CONFLICT clauses, no non-BINARY PK collation, no quoted fake CHECK text).
        let strictFlags = try db.rows("PRAGMA table_list(\(Self.turnUsageTableName))") { row in
            SessionCatalogDatabase.integerValue(row, column: 5)
        }
        guard strictFlags.first == 1,
              Self.canonicalDDLTokens(master.sql) == Self.canonicalTurnUsageDDLTokens
        else {
            return .incompatible
        }
        let triggerCount = try db.integer(
            "SELECT count(*) FROM sqlite_master WHERE type = 'trigger' AND lower(tbl_name) = ?",
            [.text(Self.turnUsageTableName)]
        ) ?? 0
        guard triggerCount == 0 else {
            return .incompatible
        }
        struct ColumnSpec: Equatable {
            let name: String
            let type: String
            let notNull: Bool
            let pk: Int64
            let hidden: Int64
        }
        // Use `PRAGMA table_xinfo` so hidden, virtual generated, and stored generated columns are
        // visible and fail closed.
        let columns = try db.rows("PRAGMA table_xinfo(\(Self.turnUsageTableName))") { row in
            try ColumnSpec(
                name: SessionCatalogDatabase.string(row, column: 1),
                type: SessionCatalogDatabase.string(row, column: 2).uppercased(),
                notNull: SessionCatalogDatabase.integerValue(row, column: 3) != 0,
                pk: SessionCatalogDatabase.integerValue(row, column: 5),
                hidden: SessionCatalogDatabase.integerValue(row, column: 6)
            )
        }
        let expected: [ColumnSpec] = [
            ColumnSpec(name: "session_a", type: "TEXT", notNull: true, pk: 1, hidden: 0),
            ColumnSpec(name: "session_b", type: "TEXT", notNull: true, pk: 2, hidden: 0),
            ColumnSpec(name: "used", type: "INTEGER", notNull: true, pk: 0, hidden: 0),
            ColumnSpec(name: "revision", type: "INTEGER", notNull: true, pk: 0, hidden: 0)
        ]
        guard columns == expected else {
            return .incompatible
        }
        let indexes = try db.rows("PRAGMA index_list(\(Self.turnUsageTableName))") { row in
            try (
                name: SessionCatalogDatabase.string(row, column: 1),
                unique: SessionCatalogDatabase.integerValue(row, column: 2) != 0,
                origin: SessionCatalogDatabase.string(row, column: 3).lowercased(),
                partial: SessionCatalogDatabase.integerValue(row, column: 4) != 0
            )
        }
        var hasValidPrimaryKeyIndex = false
        var hasSecondEndpointIndex = false
        for index in indexes {
            // Reject any extra UNIQUE constraint or out-of-line UNIQUE index (e.g. ON CONFLICT REPLACE/IGNORE).
            if index.unique, index.origin != "pk" {
                return .incompatible
            }
            let quoted = index.name.replacingOccurrences(of: "\"", with: "\"\"")
            let keyColumns = try db.rows("PRAGMA index_xinfo(\"\(quoted)\")") { row in
                try (
                    seqno: SessionCatalogDatabase.integerValue(row, column: 0),
                    name: try? SessionCatalogDatabase.string(row, column: 2),
                    collation: SessionCatalogDatabase.string(row, column: 4).uppercased(),
                    isKey: SessionCatalogDatabase.integerValue(row, column: 5) != 0
                )
            }
            if index.origin == "pk" {
                let pkKeys = keyColumns.filter(\.isKey).sorted { $0.seqno < $1.seqno }
                guard pkKeys.count == 2,
                      pkKeys[0].name == "session_a", pkKeys[0].collation == "BINARY",
                      pkKeys[1].name == "session_b", pkKeys[1].collation == "BINARY"
                else {
                    return .incompatible
                }
                hasValidPrimaryKeyIndex = true
                continue
            }
            guard !index.partial else { continue }
            // Use `PRAGMA index_xinfo` to prove the leading key column is `session_b` with
            // `BINARY` collation (rejecting NOCASE / non-BINARY indexes that force a SCAN).
            if let leading = keyColumns.first(where: { $0.seqno == 0 && $0.isKey }),
               leading.name == "session_b",
               leading.collation == "BINARY"
            {
                hasSecondEndpointIndex = true
            }
        }
        return (hasValidPrimaryKeyIndex && hasSecondEndpointIndex) ? .compatible : .incompatible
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
