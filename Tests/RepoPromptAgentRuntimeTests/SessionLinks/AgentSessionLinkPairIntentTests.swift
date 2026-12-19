import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import XCTest

final class AgentSessionLinkPairIntentTests: XCTestCase {
    private typealias Intent = AgentSessionOversightIntent
    private typealias Store = AgentSessionOversightIntentStore
    private typealias Level = DomainAgentSessionLinkLevel
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pair-intent-\(UUID())")
    private let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let high = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private var forward: Intent {
        .init(observerSessionID: low, targetSessionID: high)
    }

    private var reverse: Intent {
        .init(observerSessionID: high, targetSessionID: low)
    }

    private var messages: Intent {
        reverse.messagesKey
    }

    private var file: URL {
        directory.appendingPathComponent(Store.filename)
    }

    private var url: URL {
        directory.appendingPathComponent("Overseer/continuity.sqlite")
    }

    private var db: OverseerContinuityStore {
        .init(databaseURL: url, profile: "temporary-overseer")
    }

    private var oldForward: FrozenLinkContinuityV1.Link {
        .init(observerSessionID: low, targetSessionID: high)
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func open(_ mode: AgentSessionOversightPersistenceMode = .enabled, policy: OverseerLegacyPolicy = .sameProfile) async -> Store {
        let store = Store(fileURL: file, backupsDirectoryURL: directory, mode: mode, legacyPolicy: policy)
        guard case .ready = await store.loadForLaunch() else { XCTFail("Missing baseline")
            return store
        }
        return store
    }

    private func review(_ store: Store) async throws -> AgentSessionLinkPairReview {
        let result = await store.pairReview(for: reverse)
        return try XCTUnwrap(result)
    }

    @discardableResult
    private func commit(_ store: Store, _ decision: Store.PairDecision) async throws -> OverseerContinuityReceipt {
        let baseline = try await review(store)
        let result = await store.confirmPair(baseline, decision: decision)
        XCTAssertEqual(result.outcome, .applied)
        await store.serializationBarrier()
        return try XCTUnwrap(db.receipt(operationID: XCTUnwrap(result.operationID)))
    }

    private func row(_ key: Intent) throws -> OverseerContinuityRow {
        try XCTUnwrap(db.rows(kind: .link).first { $0.id == key.continuityID })
    }

    func testNineChoicesSurviveRelaunchWithOnlyManageVisibleToLegacyLaunch() async throws {
        var store = await open(.dormant)
        for a in Level.allCases {
            for b in Level.allCases {
                try await commit(store, .link(forward: a, reverse: b))
                store = await open()
                let snapshot = try await review(store)
                XCTAssertEqual(snapshot.forward.token?.pair.level ?? .messages, a)
                XCTAssertEqual(snapshot.reverse.token?.pair.level ?? .messages, b)
                XCTAssertEqual(snapshot.messages.token != nil, a == .messages && b == .messages)
                let saved = await store.allIntents()
                XCTAssertEqual(saved.count, [a, b].count(where: { $0 != .messages }))
                let load = await store.readyLaunchLoad
                XCTAssertEqual(load?.tokenByPair.count, [a, b].count(where: { $0 == .manage }))
                let before = try db.rows(kind: .link)
                let unchanged = await store.confirmPair(snapshot, decision: .link(forward: a, reverse: b))
                XCTAssertEqual(unchanged.outcome, .unchanged)
                XCTAssertNil(unchanged.operationID)
                XCTAssertEqual(try db.rows(kind: .link), before)
                let frozen = try FrozenLinkContinuityV1(url)
                XCTAssertEqual(frozen.live, Set([a == .manage ? forward.continuityID : nil, b == .manage ? reverse.continuityID : nil].compactMap(\.self)))
            }
        }
    }

    func testDelayedReciprocalImportsLoseToMessagesOneSidedObserveAndUnlinkInBothReaders() async throws {
        let store = await open()
        let links = [oldForward, .init(observerSessionID: high, targetSessionID: low)]
        let incoming = try JSONEncoder().encode(links)
        for (index, choice) in [Store.PairDecision.link(forward: .messages, reverse: .messages), .link(forward: .observe, reverse: .messages), .unlink].enumerated() {
            let receipt = try await commit(store, choice)
            let rows = try db.rows(kind: .link)
            XCTAssertEqual(rows.count, 3)
            XCTAssertTrue(try row(reverse).terminal)
            XCTAssertEqual(try row(forward).terminal, index != 1)
            XCTAssertEqual(try row(messages).terminal, index != 0)
            if index == 0 { XCTAssertEqual(Set(rows.map(\.revision)), [receipt.revision]) }
            // A different source digest each time forces another real activation attempt.
            let source = Data("{\"version\":1,\"attempt\":\(index),\"links\":\(String(decoding: incoming, as: UTF8.self))}".utf8)
            try source.write(to: file)
            var frozen = try FrozenLinkContinuityV1(url)
            let decoded = try XCTUnwrap(frozen.receipt(receipt.operationID))
            XCTAssertEqual(decoded.affectedIDs, receipt.affectedIDs)
            XCTAssertEqual(decoded.revision, receipt.revision)
            XCTAssertFalse(decoded.replayed)
            try frozen.activate(source)
            XCTAssertTrue(frozen.live.isEmpty)
            let relaunched = await open()
            let visible = await relaunched.allLinkIntents()
            XCTAssertEqual(visible.map(\.level), index == 0 ? [.messages] : index == 1 ? [.observe] : [])
            XCTAssertEqual(try db.rows(kind: .link), rows)
            XCTAssertEqual(try Data(contentsOf: file), source)
        }
    }

    func testManagedDemotionFrozenAddFailureUnrelatedSaveAndRelinkKeepExactBytes() async throws {
        let store = await open()
        _ = await store.insert(forward)
        await store.serializationBarrier()
        XCTAssertEqual(try db.rows(kind: .link).count, 1, "Legacy Add does not confirm the opposite slot")
        try await commit(store, .link(forward: .observe, reverse: .messages))
        let observe = try row(forward)
        XCTAssertThrowsError(try JSONDecoder().decode(FrozenLinkContinuityV1.Link.self, from: observe.payload))
        var frozen = try FrozenLinkContinuityV1(url)
        XCTAssertFalse(try frozen.add(oldForward))
        XCTAssertTrue(frozen.live.contains(oldForward.id))
        let unrelated = FrozenLinkContinuityV1.Link(observerSessionID: UUID(), targetSessionID: UUID())
        XCTAssertTrue(try frozen.add(unrelated))
        XCTAssertEqual(try FrozenLinkContinuityV1(url).live, [unrelated.id])
        let reopened = await open()
        let restored = try await review(reopened)
        XCTAssertEqual(restored.forward.token?.pair.level, .observe)
        XCTAssertEqual(try row(forward), observe)
        let demoted = try await commit(reopened, .link(forward: .messages, reverse: .messages))
        XCTAssertEqual(try row(forward).revision, demoted.revision)
        XCTAssertTrue(try row(forward).terminal)
        XCTAssertEqual(try row(forward).payload, observe.payload)
        let peer = try row(messages)
        XCTAssertEqual(peer.revision, demoted.revision)
        try await commit(reopened, .unlink)
        XCTAssertEqual(try row(messages).payload, peer.payload)
        XCTAssertTrue(try row(messages).terminal)
        var old = try FrozenLinkContinuityV1(url)
        XCTAssertFalse(try old.add(oldForward), "Even terminal Observe is unknown to v1")
        try await commit(reopened, .link(forward: .messages, reverse: .messages))
        XCTAssertFalse(try row(messages).terminal)
        try await commit(reopened, .unlink)
        try await commit(reopened, .link(forward: .observe, reverse: .messages))
        XCTAssertFalse(try row(forward).terminal)
        XCTAssertEqual(try FrozenLinkContinuityV1(url).live, [unrelated.id])
    }

    func testOldAddCoexistsStopPreservesMessagesAndConfirmedAddConsumesGuard() async throws {
        let initial = await open()
        try await commit(initial, .link(forward: .messages, reverse: .messages))
        let peer = try row(messages)
        var old = try FrozenLinkContinuityV1(url)
        XCTAssertTrue(try old.add(oldForward), "Old Add can replace a recognized v1 guard")
        let before = try db.rows(kind: .link)
        let store = await open()
        let both = try await review(store)
        XCTAssertEqual(try db.rows(kind: .link), before)
        XCTAssertEqual(both.forward.token?.pair.level, .manage)
        XCTAssertNotNil(both.messages.token)
        let stop = try await store.remove(forward, ifCurrent: XCTUnwrap(both.forward.token))
        XCTAssertEqual(stop.outcome, .applied)
        await store.serializationBarrier()
        XCTAssertEqual(try row(messages), peer)
        let baseline = try await review(store)
        let unreviewed = await store.insert(forward)
        XCTAssertEqual(unreviewed.outcome, .blocked)
        let stale = await store.insert(forward, confirmed: both)
        XCTAssertEqual(stale.outcome, .tokenMismatch, "The same Messages token cannot validate a changed direction")
        let untouched = try await review(store)
        XCTAssertEqual(untouched, baseline)
        let other = try row(reverse)
        let added = await store.insert(forward, confirmed: baseline)
        XCTAssertEqual(added.outcome, .applied)
        await store.serializationBarrier()
        let receipt = try XCTUnwrap(db.receipt(operationID: XCTUnwrap(added.operationID)))
        XCTAssertEqual(try row(messages).revision, receipt.revision)
        XCTAssertTrue(try row(messages).terminal)
        XCTAssertEqual(try row(forward).revision, receipt.revision)
        XCTAssertEqual(try row(reverse), other)
        XCTAssertEqual(try FrozenLinkContinuityV1(url).live, [forward.continuityID])
        let reopened = await open()
        let restored = try await review(reopened)
        XCTAssertEqual(restored.forward.token?.pair.level, .manage)
        XCTAssertNil(restored.messages.token)
        XCTAssertNil(restored.reverse.token)
    }

    func testScopedAddDoesNotConsumeUserEvidenceOrConvertProvenance() async throws {
        let store = await open()
        try await commit(store, .link(forward: .messages, reverse: .messages))
        let peer = try row(messages)
        let scoped = Intent(observerSessionID: low, targetSessionID: high, sourceScopeID: UUID())
        let result = await store.insert(scoped)
        await store.serializationBarrier()
        XCTAssertEqual(try row(messages), peer)
        let original = try row(forward)
        let otherScope = await store.insert(.init(observerSessionID: low, targetSessionID: high, sourceScopeID: UUID()))
        XCTAssertEqual(otherScope.outcome, .blocked)
        let takeover = await store.insert(forward)
        XCTAssertEqual(takeover.outcome, .blocked)
        let review = try await review(store)
        let edit = await store.confirmPair(review, decision: .link(forward: .observe, reverse: .messages))
        XCTAssertEqual(edit.outcome, .blocked)
        try await commit(store, .link(forward: .manage, reverse: .observe))
        XCTAssertEqual(try row(forward), original)
        let token = try XCTUnwrap(result.token(for: scoped))
        let current = await store.isCurrent(token)
        XCTAssertTrue(current)
        try await commit(store, .link(forward: .manage, reverse: .messages))
        _ = await store.remove(scoped, ifCurrent: token)
        await store.serializationBarrier()
        let remaining = await store.allLinkIntents()
        XCTAssertEqual(remaining, [messages])
    }

    func testDisjointShapesUnknownColumnsAndMalformedRowsStayInactiveAndProtected() async throws {
        let legacy = "\"observerSessionID\":\"\(low)\",\"targetSessionID\":\"\(high)\""
        let observe = "\"version\":2,\"level\":\"observe\",\"holderID\":\"\(low)\",\"subjectID\":\"\(high)\""
        let invalid = [
            "\(legacy),\"level\":null", "\(legacy),\"version\":1", "\(legacy),\(observe)",
            "\(legacy),\"sourceScopeID\":null", "\(legacy),\"sourceScopeID\":42",
            "\(observe),\"sourceScopeID\":\"\(UUID())\"", "\(observe),\"lowID\":null",
            "\(observe),\"level\":\"observe\"", observe.replacingOccurrences(of: ":2", with: ":3"),
            observe.replacingOccurrences(of: "observe", with: "manage"),
            observe.replacingOccurrences(of: high.uuidString, with: low.uuidString),
            "\"version\":2,\"level\":\"messages\",\"lowID\":\"\(high)\",\"highID\":\"\(low)\""
        ]
        var row = try forward.linkRow()
        row.revision = 1
        for fields in invalid {
            row.payload = Data("{\(fields)}".utf8)
            XCTAssertThrowsError(try Intent.decodeLink(row), fields)
        }
        row.payload = Data("{\(observe)}".utf8)
        XCTAssertEqual(try Intent.decodeLink(row).level, .observe)
        row.anchorID = low.uuidString
        XCTAssertThrowsError(try Intent.decodeLink(row))
        row.anchorID = high.uuidString
        row.id = reverse.continuityID
        XCTAssertThrowsError(try Intent.decodeLink(row))
        row.id = forward.continuityID
        row.capabilities = ["manage"]
        XCTAssertThrowsError(try Intent.decodeLink(row))
        row.terminal = true
        let unrelated = Intent(observerSessionID: UUID(), targetSessionID: UUID())
        _ = try db.commit(operationID: UUID(), origin: "fixture", mutations: [
            .put(row, expectedRevision: nil), .put(unrelated.linkRow(), expectedRevision: nil)
        ])
        let original = try db.rows(kind: .link)
        let store = await open()
        let load = await store.readyLaunchLoad
        XCTAssertEqual(load?.invalidRowCount, 1)
        XCTAssertEqual(load?.pairs, [unrelated])
        let add = await store.insert(reverse)
        XCTAssertEqual(add.outcome, .blocked)
        let baseline = await store.pairReview(for: forward)
        XCTAssertNil(baseline)
        XCTAssertEqual(try db.rows(kind: .link), original)
        XCTAssertThrowsError(try JSONEncoder().encode(AgentSessionOversightIntentDocument(links: [messages])))
    }

    func testUnknownMetadataSurvivesReplacementMixedProfileAndHybridLegacyStayInactive() async throws {
        let metadata = #""extra":{"v":[1234567890123456789012345,"},\""],"flag":true}"#
        let legacy = "\"observerSessionID\":\"\(low)\",\"targetSessionID\":\"\(high)\""
        let hybrid = "{\(legacy),\"level\":\"observe\"}"
        let source = Data("{\"version\":1,\"links\":[\(hybrid)]}".utf8)
        try source.write(to: file)
        _ = await open()
        XCTAssertTrue(try db.rows(kind: .link).isEmpty)
        let mixed = try JSONEncoder().encode(AgentSessionOversightIntentDocument(links: [reverse]))
        try mixed.write(to: file)
        _ = await open(policy: .userReview)
        XCTAssertEqual(try Data(contentsOf: file), mixed)
        XCTAssertTrue(try db.rows(kind: .link).isEmpty)
        try source.write(to: file)
        var original = try forward.linkRow()
        original.payload = Data("{\(legacy),\(metadata)}".utf8)
        _ = try db.commit(operationID: UUID(), origin: "fixture", mutations: [.put(original, expectedRevision: nil)])
        let store = await open()
        try await commit(store, .link(forward: .observe, reverse: .messages))
        let edited = try row(forward)
        XCTAssertTrue(String(decoding: edited.payload, as: UTF8.self).contains(metadata))
        XCTAssertEqual(try Intent.decodeLink(edited).level, .observe)
        XCTAssertEqual(try Data(contentsOf: file), source)
    }

    func testCoexistenceConfirmedEditPreservesUnchangedDirectionAndRetiresOnlyPeer() async throws {
        let first = await open()
        try await commit(first, .link(forward: .messages, reverse: .messages))
        var old = try FrozenLinkContinuityV1(url)
        XCTAssertTrue(try old.add(oldForward))
        let store = await open()
        let before = try await review(store)
        let direction = try row(forward)
        let receipt = try await commit(store, .link(forward: .manage, reverse: .messages))
        XCTAssertEqual(receipt.affectedIDs, [messages.continuityID])
        let after = try await review(store)
        XCTAssertEqual(after.forward, before.forward)
        XCTAssertEqual(try row(forward), direction)
        XCTAssertTrue(try row(messages).terminal)
        let reused = await store.insert(.init(observerSessionID: low, targetSessionID: high, sourceScopeID: UUID()))
        XCTAssertEqual(reused.outcome, .unchanged)
        XCTAssertEqual(reused.token(for: forward), before.forward.token)
        XCTAssertNil(reused.token(for: forward)?.pair.sourceScopeID)
    }

    func testStaleReviewLosesToReassertionAndOtherWriterWithoutRebase() async throws {
        let store = await open()
        let first = await store.insert(forward)
        await store.serializationBarrier()
        let stale = try await review(store)
        let second = await store.insert(forward)
        XCTAssertEqual(first.token(for: forward), second.token(for: forward))
        let rejected = await store.confirmPair(stale, decision: .unlink)
        XCTAssertEqual(rejected.outcome, .tokenMismatch)
        let current = try await review(store)
        let concurrent = await open()
        _ = await concurrent.insert(reverse)
        await concurrent.serializationBarrier()
        let before = try db.rows(kind: .link)
        let lost = await store.confirmPair(current, decision: .link(forward: .messages, reverse: .messages))
        await store.serializationBarrier()
        await store.retrySaving()
        let state = await store.saveState
        XCTAssertEqual(state, "failed")
        XCTAssertNil(try db.receipt(operationID: XCTUnwrap(lost.operationID)))
        XCTAssertEqual(try db.rows(kind: .link), before)
        let blocked = await store.pairReview(for: reverse)
        XCTAssertNil(blocked)
    }

    func testSavedAgentsMapReaderFixtureContractAndSQLiteReplay() async throws {
        struct FixtureDocument: Decodable {
            struct Invariants: Decodable {
                let claimsLiveRights: Bool
                let authorityFromOwnerAnchorForbidden: Bool
                let mutatesSQLiteOnRead: Bool
                let linkActivitySQLiteRole: String

                enum CodingKeys: String, CodingKey {
                    case claimsLiveRights = "claims_live_rights"
                    case authorityFromOwnerAnchorForbidden = "authority_from_owner_anchor_forbidden"
                    case mutatesSQLiteOnRead = "mutates_sqlite_on_read"
                    case linkActivitySQLiteRole = "link_activity_sqlite_role"
                }
            }

            struct FixtureRow: Decodable {
                let caseName: String
                let kind: OverseerContinuityKind
                let id: String
                let ownerID: String?
                let anchorID: String?
                let payload: String
                let terminal: Bool
                let revision: Int64

                enum CodingKeys: String, CodingKey {
                    case caseName = "case"
                    case kind, id, payload, terminal, revision
                    case ownerID = "owner_id"
                    case anchorID = "anchor_id"
                }

                var continuityRow: OverseerContinuityRow {
                    OverseerContinuityRow(
                        kind: kind,
                        id: id,
                        ownerID: ownerID,
                        anchorID: anchorID,
                        payload: Data(payload.utf8),
                        terminal: terminal,
                        revision: revision
                    )
                }
            }

            let contractVersion: Int
            let invariants: Invariants
            let rows: [FixtureRow]
            let expected: AgentsMapSavedEdgeSnapshot

            enum CodingKeys: String, CodingKey {
                case contractVersion = "contract_version"
                case invariants, rows, expected
            }
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixtureURL = repoRoot.appendingPathComponent("docs/spec/agents-map-saved-link-reader-fixture.v1.json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let fixture = try JSONDecoder().decode(FixtureDocument.self, from: fixtureData)

        XCTAssertEqual(fixture.contractVersion, 1)
        XCTAssertFalse(fixture.invariants.claimsLiveRights)
        XCTAssertTrue(fixture.invariants.authorityFromOwnerAnchorForbidden)
        XCTAssertFalse(fixture.invariants.mutatesSQLiteOnRead)
        XCTAssertEqual(fixture.invariants.linkActivitySQLiteRole, "timestamps_only")

        let snapshot = AgentsMapSavedEdgeReader.read(rows: fixture.rows.map(\.continuityRow))
        XCTAssertEqual(snapshot, fixture.expected)
        XCTAssertFalse(snapshot.claimsLiveRights)
        XCTAssertTrue(snapshot.edges.allSatisfy { !$0.claimsLiveRights })
        XCTAssertTrue(snapshot.edges.allSatisfy { $0.lowSessionID.uuidString < $0.highSessionID.uuidString })

        // Verify peer-only edge never infers authority from owner_id/anchor_id columns.
        let peerOnlyID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000201"))
        let peerEdge = try XCTUnwrap(snapshot.edges.first { $0.lowSessionID == peerOnlyID })
        XCTAssertEqual(peerEdge.lowToHighLevel, .messages)
        XCTAssertEqual(peerEdge.highToLowLevel, .messages)
        XCTAssertNil(peerEdge.lowToHighSourceScopeID)
        XCTAssertNil(peerEdge.highToLowSourceScopeID)

        // Verify scoped provenance survives without conferring live consent.
        let scopedID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000501"))
        let scopedEdge = try XCTUnwrap(snapshot.edges.first { $0.lowSessionID == scopedID })
        let expectedScopeID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000501"))
        XCTAssertEqual(scopedEdge.lowToHighSourceScopeID, expectedScopeID)
        XCTAssertFalse(scopedEdge.claimsLiveRights)

        // Replay valid, terminal, and stale-JSON cases through real SQLite continuity storage.
        let store = await open()
        try await commit(store, .link(forward: .messages, reverse: .messages))
        let rowsBeforeRead = try db.rows(kind: .link)
        let sqliteSnapshot = try AgentsMapSavedEdgeReader.read(from: db)
        XCTAssertEqual(try db.rows(kind: .link), rowsBeforeRead, "Reader must never mutate SQLite")
        XCTAssertEqual(sqliteSnapshot.edges.count, 1)
        XCTAssertEqual(sqliteSnapshot.edges[0].lowSessionID, low)
        XCTAssertEqual(sqliteSnapshot.edges[0].highSessionID, high)
        XCTAssertEqual(sqliteSnapshot.edges[0].lowToHighLevel, .messages)
        XCTAssertEqual(sqliteSnapshot.edges[0].highToLowLevel, .messages)
        XCTAssertEqual(Set(sqliteSnapshot.ignoredTerminalRowIDs), [forward.continuityID, reverse.continuityID])
    }
}
