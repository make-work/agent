import Foundation

package actor SecureStorageKeyManager<Provider: Hashable & Sendable> {
    private let secureService: SecureKeysService
    private let accountForProvider: @Sendable (Provider) -> SecureStorageAccount?

    private struct ReadID: Hashable {
        let account: SecureStorageAccount
        let accessMode: KeychainAccessMode
    }

    /// Keys already read or written; a nil value means the account has no key.
    private var cache = [SecureStorageAccount: String?]()
    /// Reads in progress, so windows that ask together share one.
    private var reads = [ReadID: Task<String?, any Error>]()

    package init(
        secureService: SecureKeysService = SecureKeysService(),
        accountForProvider: @escaping @Sendable (Provider) -> SecureStorageAccount?
    ) {
        self.secureService = secureService
        self.accountForProvider = accountForProvider
    }

    /// Reads each account from disk once. A failed read is not remembered, so the next call tries again.
    package func getAPIKey(
        for provider: Provider,
        accessMode: KeychainAccessMode = .interactive
    ) async throws -> String? {
        guard let account = accountForProvider(provider) else { return nil }
        if let known = cache[account] { return known }

        let id = ReadID(account: account, accessMode: accessMode)
        let read = reads[id] ?? Task { [secureService] in
            try await secureService.getAPIKey(for: account, accessMode: accessMode)
        }
        reads[id] = read
        let result = await read.result
        // Another caller finished this read, or a save or delete replaced it.
        guard reads[id] == read else { return try cache[account] ?? result.get() }
        reads[id] = nil
        let key = try result.get()
        cache.updateValue(key, forKey: account)
        return key
    }

    /// Saves to disk, then to the in-memory cache.
    package func saveAPIKey(
        _ key: String,
        for provider: Provider,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        guard let account = accountForProvider(provider) else { return }
        forget(account)
        try secureService.saveAPIKey(key, for: account, accessMode: accessMode)
        cache.updateValue(key, forKey: account)
    }

    /// Deletes from both in-memory cache and disk.
    package func deleteAPIKey(
        for provider: Provider,
        accessMode: KeychainAccessMode = .interactive
    ) throws {
        guard let account = accountForProvider(provider) else { return }
        forget(account)
        try secureService.deleteAPIKey(for: account, accessMode: accessMode)
        cache.updateValue(nil, forKey: account)
    }

    /// Secure storage repair writes to disk directly, so the next read must go there.
    package func forgetAll() {
        cache = [:]
        reads = [:]
    }

    private func forget(_ account: SecureStorageAccount) {
        cache[account] = nil
        reads = reads.filter { $0.key.account != account }
    }
}
