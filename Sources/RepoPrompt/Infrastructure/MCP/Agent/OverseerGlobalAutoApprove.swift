import Foundation
import os
import RepoPromptShared

/// The user's global Overseer auto-approve ("yolo") setting, Settings › Agent Permissions › Overseer.
///
/// Storage only: the stored value is the production input of `DelegationScopeRuntime`'s
/// `isGlobalAutoApproveEnabled`. What "on" permits is decided solely by `OverseerAuthorizationEngine`;
/// no admission or authorization code reads this setting directly. Defaults to on in Minibrain Agent
/// and off in RepoPrompt CE. Only the Settings toggle writes it; MCP `app_settings` cannot turn it on.
enum OverseerGlobalAutoApprove {
    private static let key = "agentMode.delegation.autoApproveAllRequests"
    static let defaultsKey = MCPFilesystemIdentity.current.authorityPreferenceKey(key)

    /// The user's stored choice, or the product default.
    static var userChoice: Bool {
        // Debug and Release tests must not inherit saved full access or the product default.
        // Tests that exercise full access set isEnabled explicitly.
        guard !isUnitTestProcess else { return false }
        let identity = MCPFilesystemIdentity.current
        return identity.authorityChoice(key, in: .standard, default: identity.grantsOverseerFullAccessByDefault)
    }

    private struct EnabledProviderBox: Sendable {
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
