import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import XCTest

final class AgentSessionOversightIntentStoreTests: XCTestCase {
    private final class FailureGate: @unchecked Sendable {
        private let lock = NSLock()
        private var failing = false
        func setFailing(_ value: Bool) {
            lock.withLock { failing = value }
        }

        func check() throws {
            if lock.withLock({ failing }) { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }

    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("oversight-intent-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    private var fileURL: URL {
        directory.appendingPathComponent(AgentSessionOversightIntentStore.filename)
    }

    private var databaseURL: URL {
        directory.appendingPathComponent("Overseer/continuity.sqlite")
    }

    private var database: OverseerContinuityStore {
        .init(databaseURL: databaseURL, profile: "temporary-overseer")
    }

    private func makeStore(
        mode: AgentSessionOversightPersistenceMode = .enabled,
        beforeCommit: @escaping @Sendable () throws -> Void = {}
    ) -> AgentSessionOversightIntentStore {
        .init(fileURL: fileURL, backupsDirectoryURL: directory.appendingPathComponent("Backups"), mode: mode, beforeCommit: beforeCommit)
    }

    private func pair() -> AgentSessionOversightIntent {
        .init(observerSessionID: UUID(), targetSessionID: UUID())
    }

    private func activeSavedPairs() throws -> Set<AgentSessionOversightIntent> {
        try Set(database.rows(kind: .link).filter { !$0.terminal }.map { try JSONDecoder().decode(AgentSessionOversightIntent.self, from: $0.payload) })
    }

    func testSynthetic73DirectionsKeepBothOrdersAndScopeThroughRepeatedMigration() async throws {
        let hub = UUID(), scope = UUID()
        let targets = (0 ..< 72).map { _ in UUID() }
        var directions = targets.enumerated().map { index, target in
            AgentSessionOversightIntent(observerSessionID: hub, targetSessionID: target, sourceScopeID: index == 1 ? scope : nil)
        }
        directions.append(.init(observerSessionID: targets[0], targetSessionID: hub))
        // Freeze the old wire independently of the shipping encoder.
        let links = directions.map { pair -> [String: String] in
            var row = ["observerSessionID": pair.observerSessionID.uuidString, "targetSessionID": pair.targetSessionID.uuidString]
            row["sourceScopeID"] = pair.sourceScopeID?.uuidString
            return row
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "links": links])
        try bytes.write(to: fileURL)
        var baseline: [OverseerContinuityRow]?
        for _ in 0 ..< 2 {
            let store = makeStore()
            guard case let .ready(load) = await store.loadForLaunch() else { return XCTFail("Missing migration") }
            XCTAssertEqual(load.pairs, Set(directions))
            XCTAssertEqual(load.repositoryRowCount, 73)
            XCTAssertEqual(load.invalidRowCount, 0)
            for direction in directions {
                let token = try XCTUnwrap(load.tokenByPair[direction])
                XCTAssertEqual(token.pair.sourceScopeID, direction.sourceScopeID)
                XCTAssertEqual(token.pair.level, .manage)
                XCTAssertEqual(token.pair.level.capabilities, DomainAgentSessionLinkCapability.managed)
                let receipt = await store.insert(direction)
                XCTAssertEqual(receipt.token(for: direction), token)
                XCTAssertNil(receipt.operationID)
            }
            await store.serializationBarrier()
            let rows = try database.rows(kind: .link)
            XCTAssertEqual(Set(rows.map(\.id)), Set(directions.map(\.continuityID)))
            if let baseline { XCTAssertEqual(rows, baseline) }
            baseline = rows
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
            XCTAssertEqual(try database.legacySources().map(\.bytes), [bytes])
        }
    }

    func testLegacyRowsAreMigratedWithoutRewritingSourceOrRestoringSelfPairs() async throws {
        let existing = pair()
        let selfPair = AgentSessionOversightIntent(observerSessionID: existing.observerSessionID, targetSessionID: existing.observerSessionID)
        let original = try JSONEncoder().encode(AgentSessionOversightIntentDocument(links: [existing, existing, selfPair]))
        try original.write(to: fileURL)
        let store = makeStore()
        guard case let .ready(load) = await store.loadForLaunch() else { return XCTFail("Expected continuity restore") }
        XCTAssertEqual(load.pairs, [existing])
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try activeSavedPairs(), [existing])
        XCTAssertEqual(try database.legacySources().first?.bytes, original)
    }

    func testMalformedAndFutureSourcesRemainRecoverableAndDoNotVetoLiveLinks() async throws {
        for bytes in [Data("{invalid json".utf8), Data(#"{"version":99,"links":[]}"#.utf8)] {
            try bytes.write(to: fileURL)
            let store = makeStore()
            _ = await store.loadForLaunch()
            let value = pair()
            let receipt = await store.insert(value)
            XCTAssertEqual(receipt.outcome, .applied)
            XCTAssertFalse(receipt.isDurable, "Returning a live token is not a durable write acknowledgement")
            await store.serializationBarrier()
            XCTAssertNotNil(try database.receipt(operationID: XCTUnwrap(receipt.operationID)))
            XCTAssertTrue(try activeSavedPairs().contains(value))
            XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
            XCTAssertTrue(try database.legacySources().contains { $0.bytes == bytes })
        }
    }

    func testFailedSavingKeepsLiveInsertAndRemoveAndRetriesSameOperations() async throws {
        let gate = FailureGate()
        gate.setFailing(true)
        let store = makeStore(beforeCommit: { try gate.check() })
        _ = await store.loadForLaunch()
        let value = pair()
        let inserted = await store.insert(value)
        let token = try XCTUnwrap(inserted.token(for: value))
        await store.serializationBarrier()
        let current = await store.isCurrent(token)
        let failed = await store.saveState
        XCTAssertTrue(current)
        XCTAssertEqual(failed, "failed")
        XCTAssertNil(try database.receipt(operationID: XCTUnwrap(inserted.operationID)))
        let removed = await store.remove(value, ifCurrent: token)
        await store.serializationBarrier()
        XCTAssertEqual(removed.outcome, .applied)
        let afterRemoval = await store.token(for: value)
        XCTAssertNil(afterRemoval, "A failed save cannot undo a current live revocation")
        gate.setFailing(false)
        await store.retrySaving()
        let saved = await store.saveState
        XCTAssertEqual(saved, "saved")
        XCTAssertNotNil(try database.receipt(operationID: XCTUnwrap(inserted.operationID)))
        XCTAssertNotNil(try database.receipt(operationID: XCTUnwrap(removed.operationID)))
        XCTAssertTrue(try database.rows(kind: .link).first { $0.id == value.continuityID }?.terminal == true)
        guard case let .ready(reloaded) = await makeStore().loadForLaunch() else { return XCTFail("Expected restore") }
        XCTAssertFalse(reloaded.pairs.contains(value))
    }

    /// A removal the store will never retry is still unsaved; one that a session deletion already
    /// saved is not.
    func testRemovalIsSavedDistinguishesARejectedRemovalFromOneAlreadySaved() async throws {
        let relinkedElsewhere = pair(), deleted = pair()
        let store = makeStore()
        _ = await store.loadForLaunch()
        for value in [relinkedElsewhere, deleted] {
            _ = await store.insert(value)
        }
        await store.serializationBarrier()
        let rows = try database.rows(kind: .link)
        let live = try XCTUnwrap(rows.first { $0.id == relinkedElsewhere.continuityID })
        let ended = try XCTUnwrap(rows.first { $0.id == deleted.continuityID })
        // Another writer moves one row's revision on and ends the other.
        _ = try database.commit(operationID: UUID(), origin: "fixture", mutations: [
            .put(live, expectedRevision: live.revision),
            .remove(kind: .link, id: ended.id, expectedRevision: ended.revision)
        ])

        for (value, expected) in [(relinkedElsewhere, false), (deleted, true)] {
            let current = await store.token(for: value)
            _ = try await store.remove(value, ifCurrent: XCTUnwrap(current))
            let saved = await store.removalIsSaved(of: [value])
            XCTAssertEqual(saved, expected)
            let unsaved = await store.unsavedRemovals(touching: value.targetSessionID)
            XCTAssertEqual(unsaved.contains(value), !expected)
        }
    }

    func testFailedPairSaveRetriesOneOperationWithoutPublishingHalfTheDecision() async throws {
        let gate = FailureGate()
        gate.setFailing(true)
        let store = makeStore(beforeCommit: { try gate.check() })
        _ = await store.loadForLaunch()
        let key = pair()
        guard let snapshot = await store.pairReview(for: key) else { return XCTFail("Missing empty pair") }
        let added = await store.confirmPair(snapshot, decision: .link(forward: .observe, reverse: .messages))
        let operation = try XCTUnwrap(added.operationID)
        await store.serializationBarrier()
        let state = await store.saveState
        XCTAssertEqual(state, "failed")
        XCTAssertNil(try database.receipt(operationID: operation))
        XCTAssertTrue(try database.rows(kind: .link).isEmpty)
        let stale = await store.confirmPair(snapshot, decision: .unlink)
        XCTAssertEqual(stale.outcome, .tokenMismatch)
        gate.setFailing(false)
        await store.retrySaving()
        let receipt = try XCTUnwrap(database.receipt(operationID: operation))
        let rows = try database.rows(kind: .link)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(Set(rows.map(\.revision)), [receipt.revision])
        XCTAssertEqual(rows.filter(\.terminal).map(\.id), [snapshot.reverse.key.continuityID])
        XCTAssertEqual(try rows.filter { !$0.terminal }.map { try AgentSessionOversightIntent.decodeLink($0).level }, [.observe])
    }

    func testFailedFirstOpenBlocksBlindAddUntilBaselineIsRecovered() async throws {
        let value = pair()
        let original = makeStore()
        _ = await original.loadForLaunch()
        _ = await original.insert(value)
        await original.serializationBarrier()
        let privateDirectory = databaseURL.deletingLastPathComponent()
        let parked = directory.appendingPathComponent("parked")
        try FileManager.default.moveItem(at: privateDirectory, to: parked)
        try Data("not a directory".utf8).write(to: privateDirectory)
        let recovering = makeStore()
        guard case .blocked = await recovering.loadForLaunch() else { return XCTFail("Expected failed open") }
        let unreviewed = await recovering.insert(value)
        XCTAssertEqual(unreviewed.outcome, .blocked)
        XCTAssertNil(unreviewed.operationID)
        XCTAssertNil(unreviewed.token(for: value))
        let diagnostic = try XCTUnwrap(unreviewed.saveError)
        let presentation = AgentSessionOversightPersistencePresentation(availability: .blocked(diagnostic))
        XCTAssertTrue(diagnostic.contains("New links are blocked"))
        XCTAssertEqual(presentation.noticeMessage, diagnostic, "Do not promise a live Add when the baseline could not be read")
        try FileManager.default.removeItem(at: privateDirectory)
        try FileManager.default.moveItem(at: parked, to: privateDirectory)
        await recovering.retrySaving()
        let state = await recovering.saveState
        XCTAssertEqual(state, "saved")
        let restored = await recovering.token(for: value)
        XCTAssertNotNil(restored)
        let reasserted = await recovering.insert(value)
        XCTAssertEqual(reasserted.outcome, .unchanged)
        XCTAssertEqual(reasserted.token(for: value), restored)
        XCTAssertNil(reasserted.operationID)
    }

    func testStaleTokenAndSameTokenStaleAssertionCannotRemoveReassertedLink() async throws {
        let store = makeStore()
        _ = await store.loadForLaunch()
        let value = pair()
        let first = await store.insert(value)
        let token = try XCTUnwrap(first.token(for: value))
        let reassertion = await store.insert(value)
        let staleAssertion = await store.remove(value, ifCurrent: token, assertedAt: first.assertionGeneration)
        XCTAssertEqual(staleAssertion.outcome, .tokenMismatch)
        let removed = await store.remove(value, ifCurrent: token, assertedAt: reassertion.assertionGeneration)
        XCTAssertEqual(removed.outcome, .applied)
        let readded = await store.insert(value)
        XCTAssertNotEqual(readded.token(for: value), token)
        let staleToken = await store.remove(value, ifCurrent: token)
        XCTAssertEqual(staleToken.outcome, .tokenMismatch)
        await store.serializationBarrier()
        XCTAssertTrue(try activeSavedPairs().contains(value))
    }

    func testIndependentOwnersDoNotOverwriteUnrelatedRowsAndStaleSameRowSaveFails() async throws {
        let first = makeStore(), second = makeStore()
        _ = await first.loadForLaunch()
        _ = await second.loadForLaunch()
        let a = pair(), b = pair()
        _ = await first.insert(a)
        await first.serializationBarrier()
        _ = await second.insert(b)
        await second.serializationBarrier()
        XCTAssertEqual(try activeSavedPairs(), [a, b])
        let stale = await second.insert(a)
        await second.serializationBarrier()
        let current = await second.token(for: a)
        let status = await second.saveState
        XCTAssertNotNil(current, "Explicit current-process intent still applies")
        XCTAssertEqual(status, "failed", "A stale base must not be reported as saved")
        XCTAssertNil(try database.receipt(operationID: XCTUnwrap(stale.operationID)))
        XCTAssertEqual(try activeSavedPairs(), [a, b])
        let bToken = await second.token(for: b)
        let removed = try await second.remove(b, ifCurrent: XCTUnwrap(bToken))
        await second.serializationBarrier()
        XCTAssertNotNil(try database.receipt(operationID: XCTUnwrap(removed.operationID)), "An impossible stale insert cannot strand a later removal")
        XCTAssertEqual(try activeSavedPairs(), [a])
        let finalState = await second.saveState
        XCTAssertEqual(finalState, "failed", "The rejected row is not falsely reported as saved")
    }

    func testBulkRemoveIsLiveAtomicAndLeavesUnrelatedPairsSaved() async throws {
        let store = makeStore()
        _ = await store.loadForLaunch()
        let removedID = UUID()
        let a = AgentSessionOversightIntent(observerSessionID: removedID, targetSessionID: UUID())
        let b = AgentSessionOversightIntent(observerSessionID: UUID(), targetSessionID: removedID)
        let c = pair()
        _ = await store.insert(a)
        _ = await store.insert(b)
        _ = await store.insert(c)
        await store.serializationBarrier()
        let removed = await store.removeAll(containing: removedID)
        XCTAssertEqual(removed.outcome, .applied)
        XCTAssertEqual(Set(removed.transitions.map(\.pair)), [a, b])
        let live = await store.allIntents()
        XCTAssertEqual(live, [c])
        await store.serializationBarrier()
        XCTAssertEqual(try activeSavedPairs(), [c])
    }

    func testSuppressedContinuityAcceptsOnlyLocalIntentAndPerformsNoFileIO() async {
        let store = makeStore(mode: .suppressed)
        let load = await store.loadForLaunch()
        let receipt = await store.insert(pair())
        XCTAssertEqual(load, .suppressed)
        XCTAssertEqual(receipt.outcome, .applied)
        XCTAssertEqual(receipt.saveState, "not_persisted")
        XCTAssertFalse(receipt.isDurable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testDormantContinuitySavesButDoesNotAutomaticallyRestoreAndSuppressionWins() async throws {
        let store = makeStore(mode: .dormant)
        _ = await store.loadForLaunch()
        let value = pair()
        _ = await store.insert(value)
        await store.serializationBarrier()
        XCTAssertEqual(try activeSavedPairs(), [value])
        XCTAssertFalse(AgentSessionOversightPersistenceMode.dormant.allowsAutomaticRestore)
        XCTAssertTrue(AgentSessionOversightPersistenceMode.dormant.performsProductionFileIO)
    }
}
