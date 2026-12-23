import Foundation
@testable import RepoPromptSecureStorage
import XCTest

/// Minibrain shares a Keychain service with builds up to 67. Provider keys carry over; nothing that
/// grants access does.
final class AuthorityScopedSecureStorageBackendTests: XCTestCase {
    private let scoped = [
        "rp.agent.permissions.subagent.v1", "rp.agent.permissions.codex.v1", "rp.agent.permissions.claude.v1",
        "rp.agent.permissions.openCode.v1", "rp.agent.permissions.cursor.v1", "rp.agent.permissions.grokBuild.v1",
        "rp.agent.permissions.antigravity.v1", "rp.agent.permissions.devin.v1",
        "com.repoprompt.ce.remote.iroh-identity.v1", "com.repoprompt.ce.remote.device", "com.repoprompt.ce.remote.notifications"
    ]

    func testEarlierGrantsAreNeitherReadChangedNorDeleted() throws {
        let service = EphemeralSecureKeyValueStore()
        for account in scoped { try service.save("granted earlier", for: account, accessMode: .interactive) }
        let backend = AuthorityScopedSecureStorageBackend(base: service)
        for account in scoped {
            XCTAssertThrowsError(try backend.get(for: account, accessMode: .interactive), account) {
                XCTAssertEqual($0 as? KeychainService.KeychainError, .itemNotFound)
            }
            try backend.create("granted now", for: account, accessMode: .interactive)
            XCTAssertThrowsError(try backend.create("again", for: account, accessMode: .interactive), account)
            XCTAssertEqual(try service.get(for: "b15.\(account)", accessMode: .interactive), "granted now")
            try backend.save("changed", for: account, accessMode: .interactive)
            XCTAssertEqual(try backend.get(for: account, accessMode: .interactive), "changed")
            try backend.delete(for: account, accessMode: .interactive)
            XCTAssertThrowsError(try service.get(for: "b15.\(account)", accessMode: .interactive))
            XCTAssertEqual(try service.get(for: account, accessMode: .interactive), "granted earlier")
        }
    }

    func testEveryOtherCatalogAccountKeepsItsName() throws {
        let others = SecureStorageAccountCatalog.allAccounts.map(\.identifier).filter { !scoped.contains($0) }
        XCTAssertEqual(others.count, SecureStorageAccountCatalog.allAccounts.count - 11)
        for account in others {
            XCTAssertEqual(try AuthorityScopedSecureStorageBackend.account(for: account), account)
        }
    }

    /// A grant added later without a decision about its scope must fail instead of reaching the
    /// shared service. A name that is already scoped is not in the catalog either.
    func testUnknownAccountsAreRefused() throws {
        let service = EphemeralSecureKeyValueStore()
        let backend = AuthorityScopedSecureStorageBackend(base: service)
        for account in ["rp.agent.permissions.future.v1", "b15.rp.agent.permissions.codex.v1", ""] {
            XCTAssertThrowsError(try backend.save("x", for: account, accessMode: .interactive)) {
                XCTAssertEqual($0 as? UnavailableSecureKeyValueStorageError, .unavailable)
            }
            XCTAssertThrowsError(try backend.get(for: account, accessMode: .interactive))
            XCTAssertThrowsError(try backend.delete(for: account, accessMode: .interactive))
            XCTAssertThrowsError(try service.get(for: account, accessMode: .interactive))
        }
    }

    func testEachProductWritesItsOwnTransitionLedger() {
        let names = ["dev.minibrain.agent", "dev.minibrain.agent.debug", "com.repoprompt.ce", "com.repoprompt.ce.debug", nil]
            .map(IdentityTransitionDiagnostics.applicationSupportDirectoryName(bundleIdentifier:))
        XCTAssertEqual(names, ["Minibrain Agent", "Minibrain Agent Debug", "RepoPrompt CE", "RepoPrompt CE", "RepoPrompt CE"])
    }
}
