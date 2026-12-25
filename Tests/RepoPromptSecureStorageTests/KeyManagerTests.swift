import Foundation
import os
@testable import RepoPromptSecureStorage
import XCTest

/// Every window shares one manager, so each test acts as several windows using it.
final class KeyManagerTests: XCTestCase {
    private func manager(_ backend: TestSecureStorageBackend) -> SecureStorageKeyManager<String> {
        SecureStorageKeyManager(secureService: SecureKeysService(secureStorage: backend)) { provider in
            provider.hasPrefix("grok") ? .grokAPI : .openAIAPI
        }
    }

    private func reads(_ backend: TestSecureStorageBackend) -> Int {
        backend.calls.count(where: { $0.operation == .get })
    }

    func testWindowsAskingTogetherReadAPresentOrMissingKeyOnce() async throws {
        for stored in ["fixture-value", nil] {
            let backend = TestSecureStorageBackend(values: stored.map { [.openAIAPI: $0] } ?? [:])
            let keys = manager(backend)

            try await withThrowingTaskGroup(of: String?.self) { windows in
                for _ in 0 ..< 32 {
                    windows.addTask { try await keys.getAPIKey(for: "openai") }
                }
                for try await key in windows {
                    XCTAssertEqual(key, stored)
                }
            }
            let later = try await keys.getAPIKey(for: "openai")

            XCTAssertEqual(later, stored)
            XCTAssertEqual(reads(backend), 1)
        }
    }

    func testFailedReadIsTriedAgain() async throws {
        let backend = TestSecureStorageBackend(values: [.openAIAPI: "fixture-value"])
        backend.getErrors[.openAIAPI] = .userInteractionCancelled
        let keys = manager(backend)

        do {
            _ = try await keys.getAPIKey(for: "openai")
            XCTFail("A failed read must not look like a missing key")
        } catch {
            XCTAssertEqual(error as? KeychainService.KeychainError, .userInteractionCancelled)
        }
        backend.getErrors = [:]
        let key = try await keys.getAPIKey(for: "openai")

        XCTAssertEqual(key, "fixture-value")
        XCTAssertEqual(reads(backend), 2)
    }

    func testSaveAndDeleteReachEveryProviderOnTheAccount() async throws {
        let backend = TestSecureStorageBackend()
        let keys = manager(backend)
        let missing = try await keys.getAPIKey(for: "grokBuild")
        XCTAssertNil(missing)

        try await keys.saveAPIKey("fixture-value", for: "grok")
        let saved = try await keys.getAPIKey(for: "grokBuild")
        XCTAssertEqual(saved, "fixture-value")

        try await keys.deleteAPIKey(for: "grok")
        let deleted = try await keys.getAPIKey(for: "grokBuild")
        XCTAssertNil(deleted)
        XCTAssertEqual(reads(backend), 1)
    }

    func testFailedSaveKeepsTheStoredKey() async throws {
        let backend = TestSecureStorageBackend(values: [.openAIAPI: "stored-value"])
        backend.saveErrors[.openAIAPI] = .invalidOwnerEdit
        let keys = manager(backend)

        do {
            try await keys.saveAPIKey("unsaved-value", for: "openai")
            XCTFail("Expected the save to fail")
        } catch {
            XCTAssertEqual(error as? KeychainService.KeychainError, .invalidOwnerEdit)
        }
        let key = try await keys.getAPIKey(for: "openai")
        XCTAssertEqual(key, "stored-value")
    }

    func testSaveDuringAReadWins() async throws {
        let backend = TestSecureStorageBackend(values: [.openAIAPI: "old-value"])
        let started = expectation(description: "read started")
        let release = DispatchSemaphore(value: 0)
        backend.afterGet = {
            started.fulfill()
            release.wait()
        }
        let keys = manager(backend)
        let read = Task { try await keys.getAPIKey(for: "openai") }
        await fulfillment(of: [started], timeout: 10)

        try await keys.saveAPIKey("new-value", for: "openai")
        release.signal()

        let first = try await read.value
        let later = try await keys.getAPIKey(for: "openai")
        XCTAssertEqual(first, "new-value")
        XCTAssertEqual(later, "new-value")
    }

    func testChangesNameOnlyTheAccountAndMoveTheAddressWithTheKey() async throws {
        let backend = TestSecureStorageBackend()
        let keys = manager(backend)
        // An entry is nil if a change carried anything besides its account.
        let announced = OSAllocatedUnfairLock<[SecureStorageAccount?]>(initialState: [])
        let observer = NotificationCenter.default.addObserver(forName: .storedKeyDidChange, object: keys, queue: nil) { change in
            let details = change.userInfo ?? [:]
            let account = details.count == 1 ? details["account"] as? SecureStorageAccount : nil
            announced.withLock { $0.append(account) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let addresses = OSAllocatedUnfairLock<[String]>(initialState: [])

        backend.saveErrors[.openAIAPI] = .invalidOwnerEdit
        backend.deleteErrors[.openAIAPI] = .invalidOwnerEdit
        try? await keys.saveAPIKey("fixture-value", for: "openai") { writeKey in
            try writeKey()
            addresses.withLock { $0.append("refused save") }
        }
        try? await keys.deleteAPIKey(for: "openai") { deleteKey in
            try deleteKey()
            addresses.withLock { $0.append("refused delete") }
        }
        XCTAssertEqual(announced.withLock { $0 }, [], "Nothing changed")
        XCTAssertEqual(addresses.withLock { $0 }, [])

        backend.saveErrors = [:]
        backend.deleteErrors = [:]
        try await keys.saveAPIKey("fixture-value", for: "openai") { writeKey in
            try writeKey()
            addresses.withLock { $0.append("save") }
        }
        try await keys.deleteAPIKey(for: "openai") { deleteKey in
            try deleteKey()
            addresses.withLock { $0.append("delete") }
        }
        try await keys.changeAddress(for: "openai") { addresses.withLock { $0.append("address") } }
        await keys.forgetAll()
        XCTAssertEqual(announced.withLock { $0 }, Array(repeating: .openAIAPI, count: 4))
        XCTAssertEqual(addresses.withLock { $0 }, ["save", "delete", "address"])
    }

    func testAnOvertakenSaveChangesNothing() async throws {
        let backend = TestSecureStorageBackend(values: [.openAIAPI: "old-value"])
        let keys = manager(backend)
        let revision = await keys.revision(of: "openai")
        try await keys.deleteAPIKey(for: "openai")

        for attempt in ["save", "address"] {
            do {
                if attempt == "save" {
                    try await keys.saveAPIKey("tested-value", for: "openai", unchangedSince: revision)
                } else {
                    try await keys.changeAddress(for: "openai", unchangedSince: revision) { XCTFail("Must not run") }
                }
                XCTFail("The \(attempt) was overtaken by the deletion")
            } catch {
                XCTAssertTrue(error is StoredKeyChangedError, attempt)
            }
        }
        XCTAssertNil(backend.value(for: .openAIAPI))

        let current = await keys.revision(of: "openai")
        try await keys.saveAPIKey("tested-value", for: "openai", unchangedSince: current)
        XCTAssertEqual(backend.value(for: .openAIAPI), "tested-value")
    }

    func testRepairedKeyIsReadAfterForgetting() async throws {
        let backend = TestSecureStorageBackend()
        let keys = manager(backend)
        let missing = try await keys.getAPIKey(for: "openai")
        XCTAssertNil(missing)

        try backend.save("repaired-value", for: SecureStorageAccount.openAIAPI.identifier, accessMode: .interactive)
        await keys.forgetAll()
        let repaired = try await keys.getAPIKey(for: "openai")
        XCTAssertEqual(repaired, "repaired-value")
    }
}
