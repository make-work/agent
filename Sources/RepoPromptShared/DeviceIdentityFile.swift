import Darwin
import Foundation

/// One UUID in a file. The app and its helper may both create it on first use; exactly one wins
/// and the other reads the winner.
public enum DeviceIdentityFile {
    public enum Failure: Error, Equatable {
        case unsafe(String), unreadable(String), unavailable(String, code: Int32)
    }

    public static func loadOrCreate(at url: URL) throws -> String {
        if let existing = try load(url) { return existing }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let id = UUID().uuidString
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(id).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.unavailable(temporary.path, code: errno) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(id.utf8))
        try handle.synchronize()
        try handle.close()

        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 { return id }
        guard errno == EEXIST, let winner = try load(url) else { throw Failure.unavailable(url.path, code: errno) }
        return winner
    }

    private static func load(_ url: URL) throws -> String? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unsafe(url.path)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_uid == getuid(), status.st_nlink == 1 else {
            throw Failure.unsafe(url.path)
        }
        guard let data = try handle.read(upToCount: 128), let text = String(data: data, encoding: .utf8),
              let id = UUID(uuidString: text.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw Failure.unreadable(url.path) }
        return id.uuidString
    }
}
