import Foundation
import RepoPromptCodexProvider

/// Narrow app-runtime surface consumed by `Features/Settings` without depending on `App/WindowStateManager`.
@MainActor
protocol SettingsProviderRuntimeHost: AnyObject {
    var remoteGatewayController: RemoteGatewayController { get }

    func stopCodexSessionsAndSignOut() async -> CodexManagedAuthLogoutResult
    func configureRemoteGateway()
}

@MainActor
enum SettingsProviderRuntimeAccess {
    /// Installed by app composition (`WindowStatesManager`) so Settings views and view models
    /// can access the remote gateway and sign-out without importing `App/`.
    static var currentProvider: (@MainActor () -> any SettingsProviderRuntimeHost)?

    static var current: (any SettingsProviderRuntimeHost)? {
        currentProvider?()
    }
}
