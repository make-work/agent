import Foundation

package extension Notification.Name {
    /// A stored key, or the address it is sent to, changed. The object is the key manager and
    /// `userInfo["account"]` says which account. `userInfo["consentOnly"]` is set if only the consent to
    /// send it over HTTP was withdrawn. The key itself is never included.
    static let storedKeyDidChange = Notification.Name("storedKeyDidChange")
}

/// A tested key was not saved because the account changed during the test.
package struct StoredKeyChangedError: LocalizedError {
    package var errorDescription: String? {
        "These settings were changed in another window during the test, so nothing was saved. Check them and save again."
    }
}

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
    /// Counts the changes to each account, so a save can tell that it was overtaken.
    private var revisions = [SecureStorageAccount: Int]()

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

    package func revision(of provider: Provider) -> Int {
        accountForProvider(provider).flatMap { revisions[$0] } ?? 0
    }

    /// Saves to disk, then to the in-memory cache. Throws if the account changed since `revision`.
    /// `storeAddress` must call the closure it gets, which writes the key. No one can read the new key
    /// before `storeAddress` returns, so a key and the address it is sent to change together.
    package func saveAPIKey(
        _ key: String,
        for provider: Provider,
        accessMode: KeychainAccessMode = .interactive,
        unchangedSince revision: Int? = nil,
        storeAddress: @Sendable (_ writeKey: () throws -> Void) throws -> Void = { try $0() }
    ) throws {
        guard let account = accountForProvider(provider) else { return }
        try requireUnchanged(account, since: revision)
        forget(account)
        try storeAddress { [secureService] in
            try secureService.saveAPIKey(key, for: account, accessMode: accessMode)
        }
        cache.updateValue(key, forKey: account)
        announceChange(in: account)
    }

    /// Deletes from both in-memory cache and disk. The other parameters work as in `saveAPIKey`.
    package func deleteAPIKey(
        for provider: Provider,
        accessMode: KeychainAccessMode = .interactive,
        unchangedSince revision: Int? = nil,
        storeAddress: @Sendable (_ deleteKey: () throws -> Void) throws -> Void = { try $0() }
    ) throws {
        guard let account = accountForProvider(provider) else { return }
        try requireUnchanged(account, since: revision)
        forget(account)
        try storeAddress { [secureService] in
            try secureService.deleteAPIKey(for: account, accessMode: accessMode)
        }
        cache.updateValue(nil, forKey: account)
        announceChange(in: account)
    }

    /// For a change to the address, or only to its HTTP consent, that leaves the key alone.
    package func changeAddress(
        for provider: Provider,
        unchangedSince revision: Int? = nil,
        consentOnly: Bool = false,
        _ storeAddress: @Sendable () -> Void
    ) throws {
        guard let account = accountForProvider(provider) else { return }
        try requireUnchanged(account, since: revision)
        storeAddress()
        announceChange(in: account, consentOnly: consentOnly)
    }

    private func requireUnchanged(_ account: SecureStorageAccount, since revision: Int?) throws {
        if let revision, revision != revisions[account] ?? 0 { throw StoredKeyChangedError() }
    }

    /// Secure storage repair writes to disk directly, so the next read must go there.
    package func forgetAll() {
        let known = Array(cache.keys)
        cache = [:]
        reads = [:]
        for account in known {
            announceChange(in: account)
        }
    }

    private func announceChange(in account: SecureStorageAccount, consentOnly: Bool = false) {
        revisions[account, default: 0] += 1
        var details: [String: Any] = ["account": account]
        if consentOnly { details["consentOnly"] = true }
        NotificationCenter.default.post(name: .storedKeyDidChange, object: self, userInfo: details)
    }

    private func forget(_ account: SecureStorageAccount) {
        cache[account] = nil
        reads = reads.filter { $0.key.account != account }
    }
}
