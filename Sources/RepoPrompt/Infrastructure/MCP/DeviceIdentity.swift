import Foundation
import RepoPromptShared

/// A persistent identifier for this product on this Mac account.
struct DeviceIdentity {
    static let shared = DeviceIdentity() // singleton

    let id: String?

    private init() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(MCPFilesystemIdentity.current.deviceIdentityRelativePath)")
        id = DeviceIdentityFile.identifier(for: MCPFilesystemIdentity.current.product, at: url)
    }
}
