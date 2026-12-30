import CryptoKit
import Foundation
import os
@testable import RepoPromptDomainRuntime
import XCTest

final class AgentsMapConnectionTests: XCTestCase {
    private var tempDirectory: URL!
    private var recordURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsMapConnectionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        recordURL = tempDirectory.appendingPathComponent(AgentsMapConnection.recordFileName, isDirectory: false)
    }

    func testRepeatedParsingPreservesUTCAndTimestampPrecision() async {
        let connection = AgentsMapConnection(recordURL: recordURL)
        for _ in 0 ..< 2 {
            let parsed = await connection.parseUTCDate("1970-01-01T01:00:00+01:00")
            XCTAssertEqual(parsed, Date(timeIntervalSince1970: 0))
            let date = Date(timeIntervalSince1970: 0.125)
            let text = await connection.formatUTCDate(date)
            XCTAssertEqual(text, "1970-01-01T00:00:00Z")
            XCTAssertEqual(DomainAgentRunSnapshot.parseTimestamp("1970-01-01T01:00:00.125+01:00"), date)
            XCTAssertEqual(DomainAgentRunSnapshot.timestamp(date), "1970-01-01T00:00:00.125Z")
        }
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDirectory.path)
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    func testCreateAcceptsReturnedTokenAndWritesHashed0600Record() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let fixedDate = Date(timeIntervalSince1970: 1_798_098_660) // 2026-12-24T07:51:00Z
        let payloadData = try await connection.connect(ifUnchanged: connection.snapshot(), at: fixedDate)

        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["version", "token", "token_id", "connected_at"])
        XCTAssertEqual(payload["version"] as? Int, 1)
        let token = try XCTUnwrap(payload["token"] as? String)
        let tokenID = try XCTUnwrap(payload["token_id"] as? String)
        let connectedAt = try XCTUnwrap(payload["connected_at"] as? String)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { ("0" ... "9").contains($0) || ("a" ... "f").contains($0) })
        XCTAssertEqual(connectedAt, "2026-12-24T07:51:00Z")

        let expectedDigest = SHA256.hash(data: Data(token.utf8))
        let expectedTokenID = expectedDigest.prefix(6).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(tokenID, expectedTokenID)

        let state = await connection.state()
        XCTAssertEqual(state, .connected(tokenID: tokenID, at: fixedDate))
        let accepted = await connection.accepts(token)
        XCTAssertTrue(accepted)

        // File contents and mode: 0600, raw token never appears on disk.
        let attrs = try FileManager.default.attributesOfItem(atPath: recordURL.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
        let diskBytes = try Data(contentsOf: recordURL)
        let diskText = try XCTUnwrap(String(data: diskBytes, encoding: .utf8))
        XCTAssertFalse(diskText.contains(token))
        let diskJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: diskBytes) as? [String: Any])
        XCTAssertEqual(Set(diskJSON.keys), ["version", "token_sha256", "connected_at"])
        XCTAssertEqual(diskJSON["token_sha256"] as? String, Data(expectedDigest).base64EncodedString())

        // Variants and bad values are all refused without trimming or case folding.
        for rejected in ["", " ", token + "\n", " " + token, token.uppercased(), String(repeating: "0", count: 64)] {
            let ok = await connection.accepts(rejected)
            XCTAssertFalse(ok, "Should reject variant: \(rejected.debugDescription)")
        }
    }

    func testReplaceInvalidatesOldTokenAndLateRevokeWithOldTokenLeavesNewRecordIntact() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let firstToken = try await connectToken(connection)
        let secondToken = try await connectToken(connection)
        XCTAssertNotEqual(firstToken, secondToken)

        let oldAccepted = await connection.accepts(firstToken)
        let newAccepted = await connection.accepts(secondToken)
        XCTAssertFalse(oldAccepted)
        XCTAssertTrue(newAccepted)

        let staleRevoke = try await connection.revoke(firstToken)
        XCTAssertFalse(staleRevoke)
        let liveID = await connection.cachedTokenID
        XCTAssertNotNil(liveID)
        let stillAccepted = await connection.accepts(secondToken)
        XCTAssertTrue(stillAccepted)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordURL.path))

        let validRevoke = try await connection.revoke(secondToken)
        XCTAssertTrue(validRevoke)
        let revokedID = await connection.cachedTokenID
        XCTAssertNil(revokedID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
        let secondState = await connection.state()
        XCTAssertEqual(secondState, .notConnected)

        let repeatRevoke = try await connection.revoke(secondToken)
        XCTAssertFalse(repeatRevoke)
    }

    func testConsentExpiresEvenWhenAConnectionIsCreatedThenRemoved() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let empty = await connection.snapshot()
        _ = try await connectToken(connection)
        try await connection.disconnect(ifUnchanged: connection.snapshot())
        do {
            _ = try await connection.connect(ifUnchanged: empty)
            XCTFail("An earlier approval must not undo Disconnect")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
    }

    func testManualActionsCompareMoreThanTheDisplayedTokenID() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let token = try await connectToken(connection)
        let displayed = await connection.snapshot()
        let original = try await authorization(connection, token)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: recordURL)) as? [String: Any])
        let hash = try XCTUnwrap(record["token_sha256"] as? String)
        var digest = try XCTUnwrap(Data(base64Encoded: hash))
        digest[digest.count - 1] ^= 1
        record["token_sha256"] = digest.base64EncodedString()
        let changed = try JSONSerialization.data(withJSONObject: record)
        try changed.write(to: recordURL, options: .atomic)
        let current = await connection.state()
        XCTAssertEqual(displayed.state, current)
        XCTAssertFalse(original.isCurrent)
        let rejected = await connection.controlAuthorization(token)
        XCTAssertNil(rejected)
        try await assertRejected(true, on: connection, using: displayed)
        do {
            _ = try await connection.connect(ifUnchanged: displayed)
            XCTFail("Stale replacement succeeded")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        do {
            try await connection.disconnect(ifUnchanged: displayed)
            XCTFail("Stale disconnect succeeded")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        XCTAssertEqual(try Data(contentsOf: recordURL), changed)
    }

    func testMissingRecordAcceptsNothingAndDisconnectSucceeds() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let state = await connection.state()
        XCTAssertEqual(state, .notConnected)
        let accepted = await connection.accepts(String(repeating: "a", count: 64))
        XCTAssertFalse(accepted)
        let revoked = try await connection.revoke(String(repeating: "a", count: 64))
        XCTAssertFalse(revoked)
        try await connection.disconnect(ifUnchanged: connection.snapshot())
        let afterState = await connection.state()
        XCTAssertEqual(afterState, .notConnected)
    }

    func testMalformedRecordsAreUnreadableNeverNotConnected() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let validHash = Data(repeating: 0xAB, count: 32).base64EncodedString()
        let shortHash = Data(repeating: 0xAB, count: 16).base64EncodedString()
        let malformedDocuments: [String] = [
            "{",
            "[]",
            #"{"version":2,"token_sha256":"\#(validHash)","connected_at":"2026-12-24T07:51:00Z"}"#,
            #"{"version":"1","token_sha256":"\#(validHash)","connected_at":"2026-12-24T07:51:00Z"}"#,
            #"{"version":1,"token_sha256":"not-valid-base64!!!","connected_at":"2026-12-24T07:51:00Z"}"#,
            #"{"version":1,"token_sha256":"\#(shortHash)","connected_at":"2026-12-24T07:51:00Z"}"#,
            #"{"version":1,"token_sha256":"\#(validHash)","connected_at":"not-a-date"}"#,
            #"{"version":1,"token_sha256":"\#(validHash)","connected_at":"2026-12-24T07:51:00Z","extra":true}"#
        ]
        for raw in malformedDocuments {
            try Data(raw.utf8).write(to: recordURL, options: .atomic)
            let state = await connection.state()
            XCTAssertEqual(state, .unreadable, "Expected unreadable for: \(raw)")
            let accepted = await connection.accepts("anything")
            XCTAssertFalse(accepted, "Malformed record must accept nothing: \(raw)")
        }
    }

    func testUnreadableRecordRequiresExplicitDisconnectBeforeConnecting() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let corrupt = Data("{".utf8)
        try corrupt.write(to: recordURL)
        let unreadable = await connection.snapshot()
        XCTAssertEqual(unreadable.state, .unreadable)
        do {
            _ = try await connection.connect(ifUnchanged: unreadable)
            XCTFail("Unreadable record was replaced")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        XCTAssertEqual(try Data(contentsOf: recordURL), corrupt)
        try await connection.disconnect(ifUnchanged: unreadable)
        let state = await connection.state()
        XCTAssertEqual(state, .notConnected)

        let replacement = try await connectToken(connection)
        do {
            try await connection.disconnect(ifUnchanged: unreadable)
            XCTFail("A stale disconnect removed the replacement connection")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        let accepted = await connection.accepts(replacement)
        XCTAssertTrue(accepted)
    }

    func testWriteIntoUnwritableDirectoryThrowsAndPreservesPreviousToken() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let originalToken = try await connectToken(connection)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tempDirectory.path)
        defer {
            _ = try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDirectory.path)
        }

        do {
            _ = try await connection.connect(ifUnchanged: connection.snapshot())
            XCTFail("Expected write into read-only directory to throw")
        } catch {
            // Expected failure
        }

        let stillAccepted = await connection.accepts(originalToken)
        XCTAssertTrue(stillAccepted)
    }

    func testControlPermissionIsBearerBoundNotifiedAndNeverPersisted() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        try await assertRejected(true, on: connection, using: connection.snapshot())
        let token = try await connectToken(connection)
        let bytes = try Data(contentsOf: recordURL)
        let original = try await authorization(connection, token)
        XCTAssertFalse(original.routineAllowed)
        XCTAssertTrue(original.isCurrent)

        let changes = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(forName: AgentsMapConnection.didChange, object: connection, queue: nil) { _ in
            changes.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        XCTAssertFalse(original.isCurrent)
        let granted = try await authorization(connection, token)
        XCTAssertEqual(granted.connectionID, original.connectionID)
        XCTAssertNotEqual(granted.generation, original.generation)
        XCTAssertTrue(granted.routineAllowed)
        let invalid = await connection.controlAuthorization(token + " ")
        XCTAssertNil(invalid)
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        let valid = await granted.revalidate()
        XCTAssertTrue(valid)
        XCTAssertEqual(changes.withLock { $0 }, 1)
        XCTAssertEqual(try Data(contentsOf: recordURL), bytes)
        let restarted = try await authorization(AgentsMapConnection(recordURL: recordURL), token)
        XCTAssertFalse(restarted.routineAllowed)

        try await connection.setRoutineAllowed(false, ifUnchanged: connection.snapshot())
        XCTAssertEqual(changes.withLock { $0 }, 2)
        XCTAssertFalse(granted.isCurrent)
        XCTAssertEqual(try Data(contentsOf: recordURL), bytes)
    }

    func testComputerUseConsentSurvivesRestartAndReplacementWithoutPersistingRoutineConsent() async throws {
        let saved = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let preference: AgentsMapConnection.ComputerUsePreference = (
            read: { saved.withLock { $0 } },
            write: { value in saved.withLock { $0 = value } }
        )
        let connection = AgentsMapConnection(recordURL: recordURL, computerUsePreference: preference)
        let initial = connection.computerUseChoice
        XCTAssertNil(initial.stored)
        let applied = try await connection.setComputerUseAllowed(true, ifUnchanged: initial)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path))
        let token = try await connectToken(connection)
        let bytes = try Data(contentsOf: recordURL)
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        let current = try await authorization(connection, token)
        XCTAssertTrue(current.computerUse.allowed)
        XCTAssertTrue(current.computerUseIsCurrent)
        let denied = try await connection.setComputerUseAllowed(false, ifUnchanged: applied)
        try await connection.setComputerUseAllowed(true, ifUnchanged: denied)
        XCTAssertFalse(current.computerUseIsCurrent)
        XCTAssertTrue(current.isCurrent)
        XCTAssertTrue(current.routineAllowed)
        do {
            try await connection.setComputerUseAllowed(nil, ifUnchanged: applied)
            XCTFail("A stale Undo must not revoke a newer opt-in")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
        XCTAssertEqual(try Data(contentsOf: recordURL), bytes)
        let older = try await authorization(AgentsMapConnection(recordURL: recordURL), token)
        XCTAssertFalse(older.computerUse.allowed)
        let restarted = AgentsMapConnection(recordURL: recordURL, computerUsePreference: preference)
        let restored = try await authorization(restarted, token)
        XCTAssertTrue(restored.computerUse.allowed)
        XCTAssertFalse(restored.routineAllowed)
        let replacement = try await connectToken(restarted)
        let fresh = try await authorization(restarted, replacement)
        XCTAssertFalse(restored.computerUseIsCurrent)
        XCTAssertTrue(fresh.computerUse.allowed)
        try await restarted.setComputerUseAllowed(nil, ifUnchanged: fresh.computerUse)
        XCTAssertNil(saved.withLock { $0 })
    }

    func testCompetingGrantsAndStalePermissionChangesLoseSnapshotRace() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let token = try await connectToken(connection)
        let off = await connection.snapshot()
        @Sendable func grant() async throws -> Bool {
            do {
                try await connection.setRoutineAllowed(true, ifUnchanged: off)
                return true
            } catch AgentsMapConnection.ConnectionError.connectionChanged { return false }
        }
        async let first = grant()
        async let second = grant()
        let results = try await [first, second]
        XCTAssertEqual(results.count(where: { $0 }), 1)

        let on = await connection.snapshot()
        let original = try await authorization(connection, token)
        try await connection.setRoutineAllowed(false, ifUnchanged: on)
        try await assertRejected(true, on: connection, using: off)
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        try await assertRejected(false, on: connection, using: on)
        let fresh = try await authorization(connection, token)
        XCTAssertTrue(fresh.routineAllowed)
        XCTAssertEqual(original.connectionID, fresh.connectionID)
        XCTAssertNotEqual(original.generation, fresh.generation)
        XCTAssertFalse(original.isCurrent)
        let stillValid = await original.revalidate()
        XCTAssertFalse(stillValid)
    }

    func testReconnectDisconnectAndRevokeInvalidateControlEvenAfterRestore() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let original = try await connectToken(connection)
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        let first = try await authorization(connection, original)
        let token = try await connectToken(connection)
        XCTAssertFalse(first.isCurrent)
        let replacement = try await authorization(connection, token)
        XCTAssertFalse(replacement.routineAllowed)
        XCTAssertNotEqual(first.connectionID, replacement.connectionID)

        let saved = try Data(contentsOf: recordURL)
        for revoke in [false, true] {
            try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
            let grant = try await authorization(connection, token)
            if revoke {
                let revoked = try await connection.revoke(token)
                XCTAssertTrue(revoked)
            } else {
                try await connection.disconnect(ifUnchanged: connection.snapshot())
            }
            XCTAssertFalse(grant.isCurrent)
            try saved.write(to: recordURL, options: .atomic)
            let restored = try await authorization(connection, token)
            XCTAssertFalse(restored.routineAllowed)
            XCTAssertNotEqual(grant.connectionID, restored.connectionID)
            XCTAssertNotEqual(grant.generation, restored.generation)
        }
    }

    func testRevalidationDropsConsentForMissingInvalidOrIdenticallyReplacedRecord() async throws {
        let connection = AgentsMapConnection(recordURL: recordURL)
        let token = try await connectToken(connection)
        let saved = try Data(contentsOf: recordURL)
        for replacement in [nil, Data("{".utf8), saved] as [Data?] {
            try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
            let grant = try await authorization(connection, token)
            if let replacement {
                try replacement.write(to: recordURL, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: recordURL)
            }
            XCTAssertTrue(grant.isCurrent, "The synchronous check must not read the file")
            let valid = await grant.revalidate()
            XCTAssertFalse(valid)
            XCTAssertFalse(grant.isCurrent)
            if replacement != saved {
                let invalid = await connection.snapshot()
                try await assertRejected(true, on: connection, using: invalid)
                try saved.write(to: recordURL, options: .atomic)
            }
            let restored = try await authorization(connection, token)
            XCTAssertNotEqual(grant.connectionID, restored.connectionID)
            XCTAssertFalse(restored.routineAllowed)
        }
    }

    func testMapDisableReenableWithoutIntermediateReadRevokesOnlyControlGeneration() async throws {
        let features = OSAllocatedUnfairLock(initialState: OptionalFeatureSnapshot())
        let connection = AgentsMapConnection(recordURL: recordURL, features: { features.withLock { $0 } })
        let token = try await connectToken(connection)
        try await connection.setRoutineAllowed(true, ifUnchanged: connection.snapshot())
        let granted = try await authorization(connection, token)
        features.withLock { $0 = $0.updated(stored: [.history: true]) }
        XCTAssertTrue(granted.isCurrent)
        let valid = await granted.revalidate()
        XCTAssertTrue(valid)
        let displayed = await connection.snapshot()
        features.withLock {
            $0 = $0.updated(stored: [.agentsMapLiveState: false, .history: true])
            $0 = $0.updated(stored: [.history: true])
        }
        XCTAssertFalse(granted.isCurrent)
        XCTAssertFalse(displayed.matchesMap(features.withLock { $0 }))
        let current = try await authorization(connection, token)
        XCTAssertEqual(current.connectionID, granted.connectionID)
        XCTAssertNotEqual(current.generation, granted.generation)
        XCTAssertFalse(current.routineAllowed)
        let off = await connection.snapshot()
        features.withLock { $0 = $0.updated(stored: [.agentsMapLiveState: false]) }
        XCTAssertFalse(current.isCurrent)
        try await assertRejected(true, on: connection, using: connection.snapshot())
        features.withLock { $0 = $0.updated(stored: [:]) }
        try await assertRejected(true, on: connection, using: off)
    }

    private func authorization(_ connection: AgentsMapConnection, _ token: String) async throws -> AgentsMapConnection.ControlAuthorization {
        let result = await connection.controlAuthorization(token)
        return try XCTUnwrap(result)
    }

    private func assertRejected(_ allowed: Bool, on connection: AgentsMapConnection, using snapshot: AgentsMapConnection.Snapshot) async throws {
        do {
            try await connection.setRoutineAllowed(allowed, ifUnchanged: snapshot)
            XCTFail("Applied a stale or unavailable permission")
        } catch AgentsMapConnection.ConnectionError.connectionChanged {}
    }

    private func connectToken(_ connection: AgentsMapConnection) async throws -> String {
        let data = try await connection.connect(ifUnchanged: connection.snapshot())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["token"] as? String)
    }
}
