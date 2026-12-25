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

    func testOnlyAChangeThatHappenedIsCountedAndAnnouncedWithoutTheKey() async throws {
        let backend = TestSecureStorageBackend()
        let keys = manager(backend)
        let before = SecureKeysService.changes(in: .openAIAPI)
        let announced = OSAllocatedUnfairLock<[SecureStorageAccount?]>(initialState: [])
        let observer = NotificationCenter.default.addObserver(forName: .storedKeyDidChange, object: nil, queue: nil) { change in
            let account = change.userInfo == nil ? change.object as? SecureStorageAccount : nil
            announced.withLock { $0.append(account) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        backend.saveErrors[.openAIAPI] = .invalidOwnerEdit
        backend.deleteErrors[.openAIAPI] = .invalidOwnerEdit
        try? await keys.saveAPIKey("fixture-value", for: "openai")
        try? await keys.deleteAPIKey(for: "openai")
        XCTAssertEqual(SecureKeysService.changes(in: .openAIAPI), before)

        backend.saveErrors = [:]
        backend.deleteErrors = [:]
        try await keys.saveAPIKey("fixture-value", for: "openai")
        try await keys.deleteAPIKey(for: "openai")
        let after = SecureKeysService.changes(in: .openAIAPI)
        XCTAssertEqual(after.saves, before.saves + 1)
        XCTAssertEqual(after.deletions, before.deletions + 1)
        XCTAssertEqual(announced.withLock { $0 }, [.openAIAPI, .openAIAPI])

        try await keys.saveAPIKey("", for: "openai")
        XCTAssertEqual(SecureKeysService.changes(in: .openAIAPI).deletions, before.deletions + 2, "Clearing the key deletes it")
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
