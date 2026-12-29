import Foundation
import os
import RepoPromptShared

/// The user's global Overseer auto-approve ("yolo") setting, Settings › Agent Permissions › Overseer.
///
/// Storage only: the stored value is the production input of `DelegationScopeRuntime`'s
/// `isGlobalAutoApproveEnabled`. What "on" permits is decided solely by `OverseerAuthorizationEngine`;
/// no admission or authorization code reads this setting directly. Only human settings controls
/// can turn it on; MCP `app_settings` cannot.
enum OverseerGlobalAutoApprove {
    private static let key = "agentMode.delegation.autoApproveAllRequests"
    static let defaultsKey = MCPFilesystemIdentity.current.authorityPreferenceKey(key)

    /// Build 86 ignores the receipt opt-in flag and treats an absent Minibrain choice as full access.
    static func seedFreshProfile(in defaults: UserDefaults, identity: MCPFilesystemIdentity) {
        guard identity.product == .minibrainAgent else { return }
        defaults.set(false, forKey: identity.authorityPreferenceKey(key))
    }

    /// Set once before stores open. No receipt I/O per window, session or authorization check.
    private static let profileDefault = OSAllocatedUnfairLock(initialState: false)

    static func fallback(for receipt: MinibrainProfileReceipt, identity: MCPFilesystemIdentity) -> Bool {
        identity.grantsOverseerFullAccessByDefault && !(receipt.kind == .fresh && receipt.requiresOverseerOptIn == true)
    }

    static func admit(_ receipt: MinibrainProfileReceipt) {
        profileDefault.withLock { $0 = fallback(for: receipt, identity: .current) }
    }

    struct Choice: Equatable {
        let stored: Bool?
        let enabled: Bool
    }

    static func choice(in defaults: UserDefaults, identity: MCPFilesystemIdentity, fallback: Bool) -> Choice {
        let storedKey = identity.authorityPreferenceKey(key)
        return Choice(
            stored: defaults.object(forKey: storedKey) == nil ? nil : defaults.bool(forKey: storedKey),
            enabled: identity.authorityChoice(key, in: defaults, default: fallback)
        )
    }

    static var currentChoice: Choice {
        guard !isUnitTestProcess else { return Choice(stored: nil, enabled: false) }
        return choice(in: .standard, identity: .current, fallback: profileDefault.withLock { $0 })
    }

    /// The user's stored choice, or the admitted profile's default.
    static var userChoice: Bool {
        // Debug and Release tests must not inherit saved full access or the product default.
        // Tests that exercise full access set isEnabled explicitly.
        guard !isUnitTestProcess else { return false }
        return MCPFilesystemIdentity.current.authorityChoice(key, in: .standard, default: profileDefault.withLock { $0 })
    }

    private struct EnabledProviderBox {
        var provider: @Sendable () -> Bool
    }

    private static let isEnabledLock = OSAllocatedUnfairLock(
        initialState: EnabledProviderBox(provider: { userChoice })
    )

    /// Injectable for tests; production reads the user's stored setting.
    static var isEnabled: @Sendable () -> Bool {
        get { isEnabledLock.withLock { $0.provider } }
        set { isEnabledLock.withLock { $0.provider = newValue } }
    }

    private static var isUnitTestProcess: Bool {
        if Bundle.main.bundleURL.pathExtension == "xctest" || NSClassFromString("XCTestCase") != nil {
            return true
        }
        // In Release, only process-intrinsic checks count; a stray environment variable must not disable full access.
        #if DEBUG
            return ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #else
            return false
        #endif
    }
}
