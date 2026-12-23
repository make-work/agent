import Foundation
import RepoPromptShared

/// A persistent identifier for this product on this Mac account.
struct DeviceIdentity {
    static let shared = DeviceIdentity() // singleton

    /// A UUID string. Minibrain leaves it empty when its file is unusable, because a substitute
    /// would look like a different device on every launch.
    let id: String?

    private init() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(MCPFilesystemIdentity.current.deviceIdentityRelativePath)")
        let stored = try? DeviceIdentityFile.loadOrCreate(at: url)
        id = switch MCPFilesystemIdentity.current.product {
        case .repoPromptCE: stored ?? UUID().uuidString
        case .minibrainAgent: stored
        }
    }
}
