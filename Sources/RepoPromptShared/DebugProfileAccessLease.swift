import Darwin
import Foundation

/// A stable sibling lock, outside the directory that snapshot publication swaps.
/// Readers/writers hold shared admission for their entire store lifetime; bootstrap
/// holds exclusive admission from capture through publication, then downgrades.
/// This coordinates cooperating processes of one product, not hostile same-user filesystem edits.
public final class DebugProfileAccessLease: @unchecked Sendable {
    public enum Failure: Error, LocalizedError {
        case busy, unsafeLock
        public var errorDescription: String? {
            switch self {
            case .busy: "This profile is in use by another app or headless runtime. Close that owner and retry; no profile was replaced."
            case .unsafeLock: "Profile admission could not be secured. No profile was replaced."
            }
        }
    }

    private let lock = NSLock()
    private var descriptor: Int32?
    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    public static func acquire(locations: AppProfileLocations, exclusive: Bool) throws -> DebugProfileAccessLease {
        guard locations.identity.isolatesState else { throw Failure.unsafeLock }
        try locations.validateWritableRoot(locations.applicationSupportRoot)
        let parent = locations.applicationSupportRoot.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent(locations.identity.debugSeedLockFileName)
        try locations.validateMetadataFile(url)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unsafeLock }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1,
                  info.st_mode & 0o077 == 0 else { throw Failure.unsafeLock }
            let mode = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
            while flock(fd, mode) != 0 {
                if errno == EINTR { continue }
                throw errno == EWOULDBLOCK || errno == EAGAIN ? Failure.busy : Failure.unsafeLock
            }
            return DebugProfileAccessLease(descriptor: fd)
        } catch {
            close(fd)
            throw error
        }
    }

    /// Called before app stores open; keep admission without excluding other writers.
    public func allowWriters() throws {
        try lock.withLock {
            guard let descriptor else { throw Failure.unsafeLock }
            while flock(descriptor, LOCK_SH | LOCK_NB) != 0 {
                if errno == EINTR { continue }
                throw Failure.unsafeLock
            }
        }
    }

    /// Proves that this still is exclusive admission to `locations`. The lock file may have been removed
    /// or replaced since, and a lock on a file that nobody else can find excludes nobody.
    public func requireExclusive(over locations: AppProfileLocations) throws {
        let path = locations.applicationSupportRoot.deletingLastPathComponent()
            .appendingPathComponent(locations.identity.debugSeedLockFileName).path
        try lock.withLock {
            var held = stat(), named = stat()
            guard let descriptor, fstat(descriptor, &held) == 0, lstat(path, &named) == 0, held.st_mode & S_IFMT == S_IFREG,
                  held.st_dev == named.st_dev, held.st_ino == named.st_ino, held.st_nlink == 1
            else { throw Failure.unsafeLock }
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                if errno == EINTR { continue }
                throw Failure.unsafeLock
            }
        }
    }

    /// Gives the profile up now, even if finished work still holds a reference.
    public func release() {
        lock.withLock {
            guard let descriptor else { return }
            flock(descriptor, LOCK_UN)
            close(descriptor)
            self.descriptor = nil
        }
    }

    deinit { release() }
}
