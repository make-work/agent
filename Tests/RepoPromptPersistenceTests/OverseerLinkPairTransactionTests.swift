import Foundation
@testable import RepoPromptPersistence
import XCTest

final class OverseerLinkPairTransactionTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("link-pair-\(UUID())")
    private let low = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let high = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    private var url: URL {
        directory.appendingPathComponent("Overseer/continuity.sqlite")
    }

    private var store: OverseerContinuityStore {
        .init(databaseURL: url, profile: "pair-test")
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }

    private func base(_ forward: Int64? = nil, reverse: Int64? = nil, messages: Int64? = nil) -> OverseerLinkPairExpectation {
        .init(lowID: low, highID: high, forward: forward, reverse: reverse, messages: messages)
    }

    private func put(_ slot: Int, expected: Int64? = nil, terminal: Bool = false) -> OverseerContinuityMutation {
        let key = base().slots[slot]
        return .put(.init(
            kind: .link,
            id: key.id,
            ownerID: key.owner,
            anchorID: key.anchor,
            payload: Data("fixture-\(slot)".utf8),
            terminal: terminal
        ), expectedRevision: expected)
    }

    func testPriorReceiptWinsOnlyForIdenticalThreeSlotPreconditions() throws {
        let id = UUID(), origin = "pair"
        let changes = [put(0), put(1, terminal: true)]
        let original = try store.commit(operationID: id, origin: origin, mutations: changes, linkPair: base())
        let later = try store.commit(operationID: UUID(), origin: "legacy", mutations: [put(2)])
        let replay = try store.commit(operationID: id, origin: origin, mutations: changes, linkPair: base())
        XCTAssertTrue(replay.replayed)
        XCTAssertEqual(replay.revision, original.revision)
        XCTAssertEqual(replay.affectedIDs, original.affectedIDs)
        XCTAssertEqual(try store.receipt(operationID: id), original)
        for changed in [base(original.revision), base(reverse: original.revision), base(messages: later.revision)] {
            XCTAssertThrowsError(try store.commit(operationID: id, origin: origin, mutations: changes, linkPair: changed)) {
                XCTAssertEqual($0 as? OverseerContinuityError, .operationConflict)
            }
        }
        XCTAssertThrowsError(try store.commit(operationID: id, origin: origin, mutations: changes)) {
            XCTAssertEqual($0 as? OverseerContinuityError, .operationConflict)
        }
        XCTAssertEqual(try store.rows(kind: .link).map(\.revision).sorted(), [original.revision, original.revision, later.revision])
    }

    func testUnchangedOppositeAndTerminalRemoveCannotBypassCAS() throws {
        let first = try store.commit(operationID: UUID(), origin: "legacy", mutations: [put(0), put(1)])
        let stale = base(first.revision, reverse: first.revision)
        let remove = OverseerContinuityMutation.remove(kind: .link, id: stale.slots[1].id, expectedRevision: first.revision)
        _ = try store.commit(operationID: UUID(), origin: "legacy", mutations: [remove])
        let rows = try store.rows(kind: .link)
        for changes in [[put(0, expected: first.revision)], [put(2), remove]] {
            let id = UUID()
            XCTAssertThrowsError(try store.commit(operationID: id, origin: "pair", mutations: changes, linkPair: stale)) {
                XCTAssertEqual($0 as? OverseerContinuityError, .revisionConflict)
            }
            XCTAssertNil(try store.receipt(operationID: id))
            XCTAssertEqual(try store.rows(kind: .link), rows)
        }
    }

    func testStaleStandaloneStopDoesNotClaimANewerTerminalRevision() throws {
        let first = try store.commit(operationID: UUID(), origin: "legacy", mutations: [put(0)])
        let newer = try store.commit(operationID: UUID(), origin: "other", mutations: [put(0, expected: first.revision, terminal: true)])
        let stop = try store.commit(operationID: UUID(), origin: "legacy", mutations: [
            .remove(kind: .link, id: base().slots[0].id, expectedRevision: first.revision)
        ])
        XCTAssertTrue(stop.affectedIDs.isEmpty)
        XCTAssertEqual(try store.rows(kind: .link).first?.revision, newer.revision)
        XCTAssertThrowsError(try store.commit(operationID: UUID(), origin: "legacy", mutations: [put(0, expected: stop.revision)])) {
            XCTAssertEqual($0 as? OverseerContinuityError, .revisionConflict)
        }
    }

    func testWrongWriteSetAndDeletedAnchorRollbackWholeEdit() throws {
        for mutations in [[put(0), put(0)], [put(0), .deletedSession(high.uuidString)], [put(1, expected: 9)]] {
            XCTAssertThrowsError(try store.commit(operationID: UUID(), origin: "pair", mutations: mutations, linkPair: base())) {
                XCTAssertEqual($0 as? OverseerContinuityError, .invalidTransition)
            }
        }
        _ = try store.commit(operationID: UUID(), origin: "delete", mutations: [.deletedSession(high.uuidString)])
        XCTAssertThrowsError(try store.commit(operationID: UUID(), origin: "pair", mutations: [put(0, terminal: true), put(2)], linkPair: base())) {
            XCTAssertEqual($0 as? OverseerContinuityError, .terminalIdentity)
        }
        XCTAssertEqual(try store.rows(kind: .link), [])
    }

    func testLegacyDigestIsStillSortedMutationArrayAndProfileIsChecked() throws {
        let id = UUID(), mutations = [put(0)]
        _ = try store.commit(operationID: id, origin: "legacy", mutations: mutations)
        let db = try SessionCatalogDatabase(url: url, readOnly: true)
        let digest = try db.rows("SELECT digest FROM operations WHERE id=?", [.text(id.uuidString)]) { try SessionCatalogDatabase.string($0) }.first
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(digest, try OverseerContinuityStore.digest(encoder.encode(mutations)))
        let wrong = OverseerContinuityStore(databaseURL: url, profile: "other")
        XCTAssertThrowsError(try wrong.commit(operationID: UUID(), origin: "pair", mutations: [put(1)], linkPair: base())) {
            XCTAssertEqual($0 as? OverseerContinuityError, .profileMismatch)
        }
        XCTAssertEqual(try store.rows(kind: .link).count, 1)
    }
}
