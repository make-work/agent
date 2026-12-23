import Darwin
import Foundation

/// File operations for a command directory inside the user's home. Every replacement and
/// removal re-checks ownership of the exact entry it displaced, so a file that appears
/// mid-operation is put back rather than lost.
enum UserSpaceCLIDirectory {
    enum Ownership {
        case missing
        case managed
        case unmanaged
    }

    enum Failure: LocalizedError, Equatable {
        case unsafeDirectory(path: String)
        case occupied(path: String)
        case movedApp(path: String)
        case notCommitted(path: String)

        var errorDescription: String? {
            switch self {
            case let .unsafeDirectory(path):
                "\(path) is not a private folder owned by you. Remove write access for other users, or move it aside, then try again."
            case let .occupied(path):
                "Another file already exists at \(path). Move it aside, then try again."
            case let .movedApp(path):
                "\(path) points to a copy of this app that is no longer there. In Settings > MCP, choose Update under CLI Tools to use this copy instead."
            case let .notCommitted(path):
                "\(path) could not be updated. Check its permissions, then try again."
            }
        }
    }

    /// Creates the missing private directories. An existing one is only inspected: its
    /// permissions belong to whoever created it.
    static func prepare(_ directory: URL) throws {
        for component in [directory.deletingLastPathComponent(), directory] {
            if mkdir(component.path, 0o700) != 0, errno != EEXIST {
                throw Failure.unsafeDirectory(path: component.path)
            }
            var info = stat()
            guard lstat(component.path, &info) == 0,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  info.st_uid == getuid(),
                  info.st_mode & mode_t(S_IWGRP | S_IWOTH) == 0
            else { throw Failure.unsafeDirectory(path: component.path) }
        }
    }

    /// Moves a prepared entry into place. The temporary entry is always consumed, except when
    /// a raced foreign entry could not be moved back and is preserved there.
    static func commit(
        _ temporary: URL,
        to destination: URL,
        ownership: (String) -> Ownership,
        beforeCommit: (() -> Void)? = nil
    ) throws {
        var beforeCommit = beforeCommit
        attempts: for _ in 0 ..< 3 {
            let current = ownership(destination.path)
            beforeCommit?()
            beforeCommit = nil

            switch current {
            case .unmanaged:
                unlink(temporary.path)
                throw Failure.occupied(path: destination.path)
            case .missing:
                if renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
                guard errno == EEXIST || errno == ENOENT else { break attempts }
            case .managed:
                guard renamex_np(temporary.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                    if errno == ENOENT { continue }
                    break attempts
                }
                guard ownership(temporary.path) != .unmanaged else {
                    if renamex_np(temporary.path, destination.path, UInt32(RENAME_SWAP)) == 0 {
                        unlink(temporary.path)
                    }
                    throw Failure.occupied(path: destination.path)
                }
                unlink(temporary.path)
                return
            }
        }
        unlink(temporary.path)
        throw Failure.notCommitted(path: destination.path)
    }

    static func remove(_ entry: URL, ownership: (String) -> Ownership) throws {
        switch ownership(entry.path) {
        case .missing: return
        case .unmanaged: throw Failure.occupied(path: entry.path)
        case .managed: break
        }
        let aside = temporaryEntry(for: entry)
        guard renamex_np(entry.path, aside.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.notCommitted(path: entry.path)
        }
        guard ownership(aside.path) == .managed else {
            _ = renamex_np(aside.path, entry.path, UInt32(RENAME_EXCL))
            throw Failure.occupied(path: entry.path)
        }
        guard unlink(aside.path) == 0 else { throw Failure.notCommitted(path: entry.path) }
    }

    static func temporaryEntry(for entry: URL) -> URL {
        entry.deletingLastPathComponent()
            .appendingPathComponent(".\(entry.lastPathComponent).\(UUID().uuidString).tmp")
    }
}
