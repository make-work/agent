import Foundation
import os

package protocol SecurePlainStringStoring {
    var persistsValuesAcrossLaunches: Bool { get }

    func getPlainValue(for account: SecureStorageAccount, accessMode: KeychainAccessMode) throws -> String?
    func savePlainValue(_ value: String, for account: SecureStorageAccount, accessMode: KeychainAccessMode) throws
    func deletePlainValue(for account: SecureStorageAccount, accessMode: KeychainAccessMode) throws
}

package extension SecurePlainStringStoring {
    var persistsValuesAcrossLaunches: Bool {
        true
    }

    func getPlainValue(for account: SecureStorageAccount) throws -> String? {
        try getPlainValue(for: account, accessMode: .interactive)
    }

    func savePlainValue(_ value: String, for account: SecureStorageAccount) throws {
        try savePlainValue(value, for: account, accessMode: .interactive)
    }

    func deletePlainValue(for account: SecureStorageAccount) throws {
        try deletePlainValue(for: account, accessMode: .interactive)
    }
}

package extension Notification.Name {
    /// A stored key was saved or deleted. The object is its `SecureStorageAccount`, never the key.
    static let storedKeyDidChange = Notification.Name("storedKeyDidChange")
}

/// Secure key storage service backed by canonical Keychain/plain UTF-8 values.
package final class SecureKeysService: Sendable {
    /// How often a stored key was saved and deleted since the app started. A running process keeps the
    /// key it was launched with, so it compares this to see whether that key may still be used.
    package struct Changes: Equatable, Sendable {
        package fileprivate(set) var saves = 0
        package fileprivate(set) var deletions = 0
    }

    private static let changeCounts = OSAllocatedUnfairLock(initialState: [SecureStorageAccount: Changes]())

    private let secureStorage: SecureKeyValueStorageBackend

    package init(
        secureStorage: SecureKeyValueStorageBackend = SecureKeyValueStorageFactory.defaultBackend()
    ) {
        self.secureStorage = secureStorage
    }

    // MARK: - API Key Storage

    package static func changes(in account: SecureStorageAccount) -> Changes {
        changeCounts.withLock { $0[account] ?? Changes() }
    }

    private static func recordChange(in account: SecureStorageAccount, isDeletion: Bool) {
        changeCounts.withLock {
            $0[account, default: Changes()].saves += isDeletion ? 0 : 1
            $0[account, default: Changes()].deletions += isDeletion ? 1 : 0
        }
        NotificationCenter.default.post(name: .storedKeyDidChange, object: account)
    }

    package func saveAPIKey(
        _ key: String,
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try secureStorage.save(key, for: account.identifier, accessMode: accessMode)
        Self.recordChange(in: account, isDeletion: key.isEmpty)
    }

    package func getAPIKey(
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) async throws -> String? {
        do {
            return try secureStorage.get(for: account.identifier, accessMode: accessMode)
        } catch KeychainService.KeychainError.itemNotFound {
            return nil
        }
    }

    package func deleteAPIKey(
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try secureStorage.delete(for: account.identifier, accessMode: accessMode)
        Self.recordChange(in: account, isDeletion: true)
    }

    // MARK: - Plain String Storage

    package func savePlainValue(
        _ value: String,
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try secureStorage.save(value, for: account.identifier, accessMode: accessMode)
    }

    package func getPlainValue(
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) throws -> String? {
        do {
            return try secureStorage.get(for: account.identifier, accessMode: accessMode)
        } catch KeychainService.KeychainError.itemNotFound {
            return nil
        }
    }

    package func deletePlainValue(
        for account: SecureStorageAccount,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        try secureStorage.delete(for: account.identifier, accessMode: accessMode)
    }
}

extension SecureKeysService: SecurePlainStringStoring {
    package var persistsValuesAcrossLaunches: Bool {
        secureStorage.persistsValuesAcrossLaunches
    }
}
