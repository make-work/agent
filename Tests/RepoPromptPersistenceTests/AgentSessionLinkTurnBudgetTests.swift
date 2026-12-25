import Foundation
import os
@testable import RepoPromptPersistence
import XCTest

final class AgentSessionLinkTurnBudgetTests: XCTestCase {
    private func makeStore(profile: String = "test-profile") -> (store: OverseerContinuityStore, root: URL, url: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TurnBudget-\(UUID().uuidString)", isDirectory: true)
        let url = root.appendingPathComponent("private/continuity.sqlite")
        return (OverseerContinuityStore(databaseURL: url, profile: profile), root, url)
    }

    func testDefaultOffCreatesNoUsageTableAndReadNeverCreatesStorage() throws {
        let (store, root, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        let pair = try XCTUnwrap(OverseerTurnUsagePair(a, b))

        // Reading before any DB exists must fail closed as storageUnavailable without creating the file or directory.
        XCTAssertThrowsError(try store.readTurnUsage(pairs: [pair])) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // Ordinary continuity operations create continuity_rows but NOT link_turn_usage_v1.
        let linkRow = OverseerContinuityRow(
            kind: .link,
            id: "\(a.uuidString):\(b.uuidString)",
            ownerID: a.uuidString,
            anchorID: b.uuidString,
            payload: Data("{}".utf8)
        )
        _ = try store.commit(operationID: UUID(), origin: "test", mutations: [.put(linkRow, expectedRevision: nil)])
        XCTAssertFalse(try store.test_turnUsageTableExists())

        // Reading after DB exists (without link_turn_usage_v1) still fails closed without creating the table.
        XCTAssertThrowsError(try store.readTurnUsage(pairs: [pair])) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertFalse(try store.test_turnUsageTableExists())

        // Deleting a session on a never-enabled profile must not create link_turn_usage_v1.
        _ = try store.commit(operationID: UUID(), origin: "delete", mutations: [.deletedSession(a.uuidString)])
        XCTAssertFalse(try store.test_turnUsageTableExists())
    }

    func testEnablementCreatesAdditiveTableWithoutChangingUserVersionOrContinuityRows() throws {
        let (store, root, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        let pair = try XCTUnwrap(OverseerTurnUsagePair(a, b))
        let linkRow = OverseerContinuityRow(
            kind: .link,
            id: "\(a.uuidString):\(b.uuidString)",
            ownerID: a.uuidString,
            anchorID: b.uuidString,
            payload: Data("{}".utf8)
        )
        let beforeReceipt = try store.commit(operationID: UUID(), origin: "test", mutations: [.put(linkRow, expectedRevision: nil)])

        try store.ensureTurnUsageTable()
        XCTAssertTrue(try store.test_turnUsageTableExists())

        // Spend twice; verify continuity_rows and profile_state.revision are NOT bumped by debits.
        let first = try store.spendTurn(pair: pair, limit: 2)
        XCTAssertEqual(first, .debited(OverseerTurnUsageRecord(pair: pair, used: 1, revision: 1)))

        let second = try store.spendTurn(pair: pair, limit: 2)
        XCTAssertEqual(second, .debited(OverseerTurnUsageRecord(pair: pair, used: 2, revision: 2)))

        let third = try store.spendTurn(pair: pair, limit: 2)
        XCTAssertEqual(third, .exhausted(OverseerTurnUsageRecord(pair: pair, used: 2, revision: 2)))

        // SQLite user_version remains 1, and readOnlyBackingIdentities (older-reader contract) succeeds.
        let db = try SessionCatalogDatabase(url: url, readOnly: true)
        XCTAssertEqual(try db.integer("PRAGMA user_version"), 1)
        XCTAssertEqual(try db.integer("SELECT revision FROM profile_state WHERE singleton=1"), beforeReceipt.revision)
        XCTAssertEqual(try db.integer("SELECT count(*) FROM operations"), 1)

        let backing = try store.readOnlyBackingIdentities()
        XCTAssertEqual(backing.sessions, [a.uuidString, b.uuidString])

        // An unrelated continuity save still works alongside link_turn_usage_v1 and preserves usage.
        let c = UUID()
        let d = UUID()
        let unrelated = OverseerContinuityRow(
            kind: .link,
            id: "\(c.uuidString):\(d.uuidString)",
            ownerID: c.uuidString,
            anchorID: d.uuidString,
            payload: Data("{}".utf8)
        )
        _ = try store.commit(operationID: UUID(), origin: "old-writer", mutations: [.put(unrelated, expectedRevision: nil)])
        XCTAssertEqual(try store.readTurnUsage(pairs: [pair]), [OverseerTurnUsageRecord(pair: pair, used: 2, revision: 2)])
    }

    func testCompetingWritersRacingForLastCreditProduceExactlyOneWinner() async throws {
        let (store, root, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        let pair = try XCTUnwrap(OverseerTurnUsagePair(a, b))
        try store.ensureTurnUsageTable()
        // Spend 2 of 3 credits so exactly 1 credit remains.
        _ = try store.spendTurn(pair: pair, limit: 3)
        _ = try store.spendTurn(pair: pair, limit: 3)

        let outcomes = try await withThrowingTaskGroup(of: OverseerTurnSpendOutcome.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    let client = OverseerContinuityStore(databaseURL: url, profile: "test-profile")
                    return try client.spendTurn(pair: pair, limit: 3)
                }
            }
            var collected: [OverseerTurnSpendOutcome] = []
            for try await outcome in group {
                collected.append(outcome)
            }
            return collected
        }

        let winners = outcomes.filter {
            if case .debited = $0 { return true }
            return false
        }
        let exhausted = outcomes.filter {
            if case .exhausted = $0 { return true }
            return false
        }
        XCTAssertEqual(winners.count, 1, "Exactly one competing writer must win the last remaining credit")
        XCTAssertEqual(exhausted.count, 7)
        XCTAssertEqual(try store.readTurnUsage(pairs: [pair]), [OverseerTurnUsageRecord(pair: pair, used: 3, revision: 3)])
    }

    func testResetUsesEndpointIndexesAndOnlyTouchesNonzeroPairsForSession() throws {
        let (store, root, _) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        try store.ensureTurnUsageTable()
        let hub = UUID()
        var hubPairs: [OverseerTurnUsagePair] = []
        var unrelatedPairs: [OverseerTurnUsagePair] = []

        // Populate 40 pairs touching `hub` (both leading session_a and trailing session_b) + 20 unrelated pairs.
        for _ in 0 ..< 40 {
            let peer = UUID()
            let pair = try XCTUnwrap(OverseerTurnUsagePair(hub, peer))
            hubPairs.append(pair)
            _ = try store.spendTurn(pair: pair, limit: 5)
        }
        for _ in 0 ..< 20 {
            let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))
            unrelatedPairs.append(pair)
            _ = try store.spendTurn(pair: pair, limit: 5)
        }

        // Verify query plans use PRIMARY KEY for session_a and secondary index for session_b (no full table scan).
        let plans = try store.test_turnUsageResetQueryPlans(forSession: hub)
        XCTAssertTrue(
            plans.leading.contains(where: { $0.contains("SEARCH link_turn_usage_v1 USING") && !$0.contains("SCAN") }),
            "Leading endpoint reset must use primary key index, got: \(plans.leading)"
        )
        XCTAssertTrue(
            plans.trailing.contains(where: { $0.contains("SEARCH link_turn_usage_v1 USING INDEX link_turn_usage_v1_session_b") }),
            "Trailing endpoint reset must use session_b index, got: \(plans.trailing)"
        )

        let updated = try store.resetTurnUsage(forSession: hub)
        XCTAssertEqual(updated.count, 40)
        XCTAssertTrue(updated.allSatisfy { $0.used == 0 && $0.revision == 2 })

        // Repeating reset when all rows are already 0 must update zero rows and leave revisions unchanged.
        let secondReset = try store.resetTurnUsage(forSession: hub)
        XCTAssertTrue(secondReset.isEmpty)
        let afterHubRead = try store.readTurnUsage(pairs: hubPairs)
        XCTAssertTrue(afterHubRead.allSatisfy { $0.used == 0 && $0.revision == 2 })

        // Unrelated pairs are completely untouched.
        let afterUnrelated = try store.readTurnUsage(pairs: unrelatedPairs)
        XCTAssertEqual(afterUnrelated.count, 20)
        XCTAssertTrue(afterUnrelated.allSatisfy { $0.used == 1 && $0.revision == 1 })
    }

    func testResumeCompareAndSwapRejectsStaleRevisionAndNonHeldCount() throws {
        let (store, root, _) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))
        try store.ensureTurnUsageTable()

        // Not held yet (used 1 < limit 2): Resume must refuse as stale.
        _ = try store.spendTurn(pair: pair, limit: 2)
        let notHeld = try store.resumeTurnUsage(pair: pair, expectedRevision: 1, expectedUsed: 1, limit: 2)
        XCTAssertEqual(notHeld, .stale(current: OverseerTurnUsageRecord(pair: pair, used: 1, revision: 1)))

        // Reach hold (used 2 == limit 2, revision 2).
        _ = try store.spendTurn(pair: pair, limit: 2)

        // Wrong revision refuses.
        let staleRev = try store.resumeTurnUsage(pair: pair, expectedRevision: 1, expectedUsed: 2, limit: 2)
        XCTAssertEqual(staleRev, .stale(current: OverseerTurnUsageRecord(pair: pair, used: 2, revision: 2)))

        // Exact CAS succeeds.
        let resumed = try store.resumeTurnUsage(pair: pair, expectedRevision: 2, expectedUsed: 2, limit: 2)
        XCTAssertEqual(resumed, .resumed(OverseerTurnUsageRecord(pair: pair, used: 0, revision: 3)))

        // New debit advances to used=1, rev=4; competing/late Resume with old rev=2 must NEVER reset newer usage!
        _ = try store.spendTurn(pair: pair, limit: 2)
        let competing = try store.resumeTurnUsage(pair: pair, expectedRevision: 2, expectedUsed: 2, limit: 2)
        XCTAssertEqual(competing, .stale(current: OverseerTurnUsageRecord(pair: pair, used: 1, revision: 4)))
        XCTAssertEqual(try store.readTurnUsage(pairs: [pair]), [OverseerTurnUsageRecord(pair: pair, used: 1, revision: 4)])
    }

    func testDeletedSessionCleansUpCompatibleUsageRowsAndBlocksFurtherSpend() throws {
        let (store, root, _) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        let c = UUID()
        let ab = try XCTUnwrap(OverseerTurnUsagePair(a, b))
        let bc = try XCTUnwrap(OverseerTurnUsagePair(b, c))
        try store.ensureTurnUsageTable()
        _ = try store.spendTurn(pair: ab, limit: 3)
        _ = try store.spendTurn(pair: bc, limit: 3)

        // Delete session `a`: removes `ab` while keeping `bc`.
        _ = try store.commit(operationID: UUID(), origin: "delete", mutations: [.deletedSession(a.uuidString)])
        XCTAssertEqual(try store.readTurnUsage(pairs: [ab]), [])
        XCTAssertEqual(try store.readTurnUsage(pairs: [bc]), [OverseerTurnUsageRecord(pair: bc, used: 1, revision: 1)])

        // Spending on a deleted session fails closed with deletedSession.
        XCTAssertThrowsError(try store.spendTurn(pair: ab, limit: 3)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .deletedSession)
        }
    }

    func testIncompatibleTableShapeAndProfileMismatchFailClosedWithoutReplacingTable() throws {
        let (store, root, url) = makeStore(profile: "profile-a")
        defer { try? FileManager.default.removeItem(at: root) }

        // Bootstrap continuity DB first.
        _ = try store.engineSettings()

        // Create an incompatible `link_turn_usage_v1` shape (missing revision column and index).
        let rawDB = try SessionCatalogDatabase(url: url)
        try rawDB.execute("CREATE TABLE link_turn_usage_v1 (session_a TEXT, session_b TEXT, used INTEGER)")
        try rawDB.execute("INSERT INTO link_turn_usage_v1 VALUES ('sentinel-a', 'sentinel-b', 7)")

        let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))
        XCTAssertThrowsError(try store.ensureTurnUsageTable()) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
        }
        XCTAssertThrowsError(try store.spendTurn(pair: pair, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
        }
        XCTAssertThrowsError(try store.readTurnUsage(pairs: [pair])) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
        }
        // Verify original table and sentinel row were NOT replaced or dropped!
        XCTAssertEqual(try rawDB.integer("SELECT count(*) FROM link_turn_usage_v1 WHERE session_a='sentinel-a'"), 1)

        // Also verify profile mismatch fails closed.
        let wrongProfile = OverseerContinuityStore(databaseURL: url, profile: "profile-b")
        XCTAssertThrowsError(try wrongProfile.readTurnUsage(pairs: [pair])) { error in
            XCTAssertEqual(error as? OverseerContinuityError, .profileMismatch)
        }
    }

    func testDowngradeRehearsalPreservesRemainingCreditAcrossOldWriterSaveAndRestart() throws {
        let (store, root, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        let pair = try XCTUnwrap(OverseerTurnUsagePair(a, b))
        try store.ensureTurnUsageTable()

        // Set N = 3 and spend 2 credits (1 remaining).
        XCTAssertEqual(try store.spendTurn(pair: pair, limit: 3), .debited(.init(pair: pair, used: 1, revision: 1)))
        XCTAssertEqual(try store.spendTurn(pair: pair, limit: 3), .debited(.init(pair: pair, used: 2, revision: 2)))

        // Simulate an older release opening the same DB (which ignores `link_turn_usage_v1`) and saving an unrelated link.
        let unrelatedRow = OverseerContinuityRow(
            kind: .link,
            id: "\(UUID().uuidString):\(UUID().uuidString)",
            ownerID: UUID().uuidString,
            anchorID: UUID().uuidString,
            payload: Data("{\"v\":1}".utf8)
        )
        let oldWriterStore = OverseerContinuityStore(databaseURL: url, profile: "test-profile")
        _ = try oldWriterStore.commit(operationID: UUID(), origin: "downgraded-writer", mutations: [.put(unrelatedRow, expectedRevision: nil)])

        // Restart & re-open on the same profile DB: exactly 1 remaining credit survives (3rd succeeds, 4th exhausts).
        let restartedStore = OverseerContinuityStore(databaseURL: url, profile: "test-profile")
        XCTAssertEqual(try restartedStore.readTurnUsage(pairs: [pair]), [.init(pair: pair, used: 2, revision: 2)])
        XCTAssertEqual(try restartedStore.spendTurn(pair: pair, limit: 3), .debited(.init(pair: pair, used: 3, revision: 3)))
        XCTAssertEqual(try restartedStore.spendTurn(pair: pair, limit: 3), .exhausted(.init(pair: pair, used: 3, revision: 3)))
    }

    func testSpendNeverCreatesMissingStorageOrMissingTable() throws {
        let (store, root, url) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }

        let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))

        // 1. Missing DB file: spend/read/reset/resume must fail closed without creating the file.
        XCTAssertThrowsError(try store.spendTurn(pair: pair, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertThrowsError(try store.resetTurnUsage(forSession: pair.sessionA)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertThrowsError(try store.resumeTurnUsage(pair: pair, expectedRevision: 0, expectedUsed: 0, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        // 2. Zero-byte DB file: spend must NOT bootstrap it; file remains 0 bytes.
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        XCTAssertThrowsError(try store.spendTurn(pair: pair, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerContinuityError, .invalidRecord)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.size] as? NSNumber)?.intValue, 0, "Spend must never bootstrap a zero-byte DB file")
        try FileManager.default.removeItem(at: url)

        // 2b. World-readable (0o755) parent directory or symlink ancestor fails closed with unsafeLocation
        //     without creating or modifying anything.
        let unsafeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TurnBudgetUnsafe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: unsafeRoot) }
        let unsafeParent = unsafeRoot.appendingPathComponent("public", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unsafeParent,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let unsafeURL = unsafeParent.appendingPathComponent("continuity.sqlite")
        FileManager.default.createFile(atPath: unsafeURL.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        let unsafeStore = OverseerContinuityStore(databaseURL: unsafeURL, profile: "test-profile")
        XCTAssertThrowsError(try unsafeStore.spendTurn(pair: pair, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerContinuityError, .unsafeLocation)
        }
        XCTAssertThrowsError(try unsafeStore.readTurnUsage(pairs: [pair])) { error in
            XCTAssertEqual(error as? OverseerContinuityError, .unsafeLocation)
        }

        // 3. Existing continuity DB without `link_turn_usage_v1`: spend must fail closed without creating the table.
        _ = try store.engineSettings()
        XCTAssertFalse(try store.test_turnUsageTableExists())
        XCTAssertThrowsError(try store.spendTurn(pair: pair, limit: 2)) { error in
            XCTAssertEqual(error as? OverseerTurnUsageError, .storageUnavailable)
        }
        XCTAssertFalse(try store.test_turnUsageTableExists())
    }

    func testNonStrictOrMissingCheckConstraintOrMissingIndexRejectedWithoutReplacing() throws {
        let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))
        let badSchemas: [(label: String, createSQL: [String])] = [
            (
                "non-STRICT table",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b))",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "missing CHECK(used >= 0)",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL, revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "missing CHECK(session_a < session_b)",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "commented-out CHECK constraints",
                [
                    """
                    CREATE TABLE link_turn_usage_v1 (
                        session_a TEXT NOT NULL,
                        session_b TEXT NOT NULL,
                        used INTEGER NOT NULL /* CHECK(used >= 0) */,
                        revision INTEGER NOT NULL CHECK(revision >= 0),
                        -- CHECK(session_a < session_b)
                        PRIMARY KEY(session_a, session_b)
                    ) STRICT
                    """,
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "hidden generated column",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), shadow TEXT GENERATED ALWAYS AS (session_a) VIRTUAL, PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "NOCASE collation session_b index",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b COLLATE NOCASE)"
                ]
            ),
            (
                "extra UNIQUE ON CONFLICT REPLACE",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), UNIQUE(session_a) ON CONFLICT REPLACE, CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "PRIMARY KEY ON CONFLICT IGNORE",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b) ON CONFLICT IGNORE, CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "COLLATE NOCASE primary key column",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT COLLATE NOCASE NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)"
                ]
            ),
            (
                "out-of-line extra UNIQUE index",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)",
                    "CREATE UNIQUE INDEX link_turn_usage_v1_extra_unique ON link_turn_usage_v1(session_a)"
                ]
            ),
            (
                "trigger attached to link_turn_usage_v1",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT",
                    "CREATE INDEX link_turn_usage_v1_session_b ON link_turn_usage_v1(session_b)",
                    "CREATE TRIGGER link_turn_usage_v1_tamper AFTER UPDATE ON link_turn_usage_v1 BEGIN UPDATE link_turn_usage_v1 SET used = 0; END"
                ]
            ),
            (
                "missing session_b secondary index",
                [
                    "CREATE TABLE link_turn_usage_v1 (session_a TEXT NOT NULL, session_b TEXT NOT NULL, used INTEGER NOT NULL CHECK(used >= 0), revision INTEGER NOT NULL CHECK(revision >= 0), PRIMARY KEY(session_a, session_b), CHECK(session_a < session_b)) STRICT"
                ]
            )
        ]

        for entry in badSchemas {
            let (store, root, url) = makeStore()
            defer { try? FileManager.default.removeItem(at: root) }
            _ = try store.engineSettings()
            let rawDB = try SessionCatalogDatabase(url: url)
            for sql in entry.createSQL {
                try rawDB.execute(sql)
            }
            try rawDB.execute("INSERT INTO link_turn_usage_v1(session_a, session_b, used, revision) VALUES ('a', 'b', 4, 1)")

            XCTAssertThrowsError(try store.ensureTurnUsageTable(), "Expected ensureTurnUsageTable to reject \(entry.label)") { error in
                XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
            }
            XCTAssertThrowsError(try store.spendTurn(pair: pair, limit: 3), "Expected spendTurn to reject \(entry.label)") { error in
                XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
            }
            XCTAssertThrowsError(try store.readTurnUsage(pairs: [pair]), "Expected readTurnUsage to reject \(entry.label)") { error in
                XCTAssertEqual(error as? OverseerTurnUsageError, .incompatibleSchema)
            }
            // Sentinel row proves the incompatible table was NOT dropped or replaced.
            XCTAssertEqual(
                try rawDB.integer("SELECT used FROM link_turn_usage_v1 WHERE session_a='a' AND session_b='b'"),
                4,
                "Incompatible table must not be replaced for \(entry.label)"
            )
        }
    }

    /// Two concurrent off-main spends for a bidirectional pair (A -> B and B -> A) must each
    /// charge exactly once, reach Hold at the limit, and Resume via CAS while the main thread is blocked.
    func testConcurrentBidirectionalPairChargingHoldAndResumeOffMainWhileMainThreadIsBlocked() async throws {
        let (store, root, _) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try store.ensureTurnUsageTable()
        let pair = try XCTUnwrap(OverseerTurnUsagePair(UUID(), UUID()))

        let summary = try await Task.detached(priority: .userInitiated) { () throws -> (Int, Int, Int64, Bool, Int, Int64) in
            let releaseMain = DispatchSemaphore(value: 0)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                    releaseMain.wait()
                }
            }
            defer { releaseMain.signal() }

            let ready = DispatchSemaphore(value: 0)
            let go = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let outcomesLock = OSAllocatedUnfairLock(initialState: [Result<OverseerTurnSpendOutcome, Error>]())

            for _ in 0 ..< 2 {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    ready.signal()
                    go.wait()
                    let outcome = Result { try store.spendTurn(pair: pair, limit: 2) }
                    outcomesLock.withLock { $0.append(outcome) }
                    group.leave()
                }
            }

            ready.wait()
            ready.wait()
            go.signal()
            go.signal()
            group.wait()

            let outcomes = outcomesLock.withLock { $0 }
            let debitedCount = try outcomes.reduce(into: 0) { count, result in
                if case .debited = try result.get() { count += 1 }
            }
            let afterBoth = try store.readTurnUsage(pairs: [pair])
            let usedAfterBoth = afterBoth.first?.used ?? -1
            let revisionAfterBoth = afterBoth.first?.revision ?? -1

            let third = try store.spendTurn(pair: pair, limit: 2)
            let heldAtLimit: Bool = if case .exhausted = third { true } else { false }

            let resumed = try store.resumeTurnUsage(
                pair: pair,
                expectedRevision: revisionAfterBoth,
                expectedUsed: usedAfterBoth,
                limit: 2
            )
            let (usedAfterResume, revisionAfterResume): (Int, Int64) = switch resumed {
            case let .resumed(record): (record.used, record.revision)
            case .stale: (-1, -1)
            }
            return (debitedCount, usedAfterBoth, revisionAfterBoth, heldAtLimit, usedAfterResume, revisionAfterResume)
        }.value

        XCTAssertEqual(summary.0, 2, "Both bidirectional spends must debit cleanly")
        XCTAssertEqual(summary.1, 2)
        XCTAssertEqual(summary.2, 2)
        XCTAssertTrue(summary.3, "Third spend at limit must enter Hold")
        XCTAssertEqual(summary.4, 0, "CAS Resume must reset pair usage to zero")
        XCTAssertEqual(summary.5, 3, "CAS Resume must advance revision")
    }
}
