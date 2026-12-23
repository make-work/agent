import Foundation

/// Stores permission documents and paired-device identities under fresh account names.
///
/// Minibrain keeps the Keychain service that Make Work builds of RepoPrompt CE used, so provider keys
/// carry over. Permissions granted to that product must not, so the accounts that hold them get a
/// prefix. The earlier items stay unread and unchanged.
final class AuthorityScopedSecureStorageBackend: SecureKeyValueStorageBackend, @unchecked Sendable {
    static let accountPrefix = "b15."
    /// Permission documents and remote identities, by the exact names in the closed catalog.
    static let scopedAccounts = Set((SecureStorageAccountCatalog.agentPermissionAccounts + [
        .remoteIrohIdentity, .remotePairedDevice, .remoteNotificationRegistration
    ]).map(\.identifier))

    private static let knownAccounts = Set(SecureStorageAccountCatalog.allAccounts.map(\.identifier))
    private let base: SecureKeyValueStorageBackend

    init(base: SecureKeyValueStorageBackend) {
        self.base = base
    }

    var persistsValuesAcrossLaunches: Bool {
        base.persistsValuesAcrossLaunches
    }

    func save(_ value: String, for key: String, accessMode: KeychainAccessMode) throws {
        try base.save(value, for: Self.account(for: key), accessMode: accessMode)
    }

    func create(_ value: String, for key: String, accessMode: KeychainAccessMode) throws {
        try base.create(value, for: Self.account(for: key), accessMode: accessMode)
    }

    func get(for key: String, accessMode: KeychainAccessMode) throws -> String {
        try base.get(for: Self.account(for: key), accessMode: accessMode)
    }

    func delete(for key: String, accessMode: KeychainAccessMode) throws {
        try base.delete(for: Self.account(for: key), accessMode: accessMode)
    }

    /// An account missing from the catalog could be a new permission document that nobody scoped, so
    /// it is refused instead of reaching the shared names.
    static func account(for key: String) throws -> String {
        guard knownAccounts.contains(key) else { throw UnavailableSecureKeyValueStorageError.unavailable }
        return scopedAccounts.contains(key) ? accountPrefix + key : key
    }
}
