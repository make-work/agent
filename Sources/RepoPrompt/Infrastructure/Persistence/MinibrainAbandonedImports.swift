import Darwin
import Foundation
import RepoPromptShared

/// Working folders of setups that were interrupted. They are never read as a profile. Only the user can
/// have them removed, and only folders that look exactly like what setup creates are offered.
enum MinibrainAbandonedImports {
    struct Item: Equatable {
        let id: UUID
        let url: URL
        let startedAt: Date
        fileprivate let device: Int32
        fileprivate let inode: UInt64
    }

    /// Asks once about everything found and removes it if `confirm` agrees. Exclusive admission proves
    /// that no setup is still using a folder.
    @discardableResult
    static func offerCleanup(_ locations: AppProfileLocations, confirm: ([Item]) -> Bool) throws -> [Item] {
        guard try !find(locations).isEmpty else { return [] }
        let lease = try DebugProfileAccessLease.acquire(locations: locations, exclusive: true)
        defer { lease.release() }
        let items = try find(locations)
        guard !items.isEmpty, confirm(items) else { return [] }
        try lease.requireExclusive(over: locations)
        // Whatever changed while the user was deciding stays.
        let unchanged = try find(locations).filter(items.contains)
        for item in unchanged {
            try FileManager.default.removeItem(at: item.url)
        }
        // Succeeds only when nothing else is kept there.
        rmdir(locations.recoveryRoot.path)
        return unchanged
    }

    static func find(_ locations: AppProfileLocations) throws -> [Item] {
        let recovery = locations.recoveryRoot
        guard FileManager.default.fileExists(atPath: recovery.path) else { return [] }
        try locations.validateWritableRoot(recovery)
        return try FileManager.default.contentsOfDirectory(atPath: recovery.path).sorted().compactMap { name in
            item(recovery.appendingPathComponent(name, isDirectory: true), domain: locations.preferencesDomain)
        }
    }

    /// Nil for anything that setup did not leave behind, such as an archived profile.
    private static func item(_ url: URL, domain: String) -> Item? {
        guard let id = UUID(uuidString: url.lastPathComponent), id.uuidString == url.lastPathComponent, let status = privateDirectory(url),
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.path), Set(names).isSubset(of: ["payload", "scratch"]),
              names.allSatisfy({ privateDirectory(url.appendingPathComponent($0)) != nil })
        else { return nil }
        let payload = url.appendingPathComponent("payload", isDirectory: true)
        if FileManager.default.fileExists(atPath: payload.appendingPathComponent(MinibrainProfileReceipt.fileName).path) {
            guard (try? MinibrainProfileReceipt.load(from: payload, domain: domain))?.transactionID == id else { return nil }
        }
        let startedAt = Date(timeIntervalSince1970: TimeInterval(status.st_birthtimespec.tv_sec))
        return Item(id: id, url: url, startedAt: startedAt, device: status.st_dev, inode: status.st_ino)
    }

    private static func privateDirectory(_ url: URL) -> stat? {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_mode & 0o777 == 0o700, status.st_uid == getuid()
        else { return nil }
        return status
    }
}
