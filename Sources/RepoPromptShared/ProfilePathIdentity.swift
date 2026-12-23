import Darwin
import Foundation

/// A path as the filesystem resolves it: the device and inode of every existing directory above
/// it, plus the names that do not exist yet. Text comparison alone misses symlinks, letter case,
/// Unicode forms and the `/System/Volumes/Data` spelling of a home directory.
struct ProfilePathIdentity {
    private struct FileID: Hashable {
        let device: dev_t
        let inode: ino_t

        init(_ status: stat) {
            device = status.st_dev
            inode = status.st_ino
        }
    }

    /// Nearest existing ancestor first, filesystem root last.
    private let existing: [FileID]
    private let missing: [String]
    private let resolvedPath: String

    init(_ url: URL) throws {
        var probe = url.standardizedFileURL
        var names: [String] = []
        var status = stat()
        while lstat(probe.path, &status) != 0 {
            guard errno == ENOENT else { throw ProfileLocationError.unavailable(probe.path) }
            guard probe.path != "/" else { throw ProfileLocationError.invalidRoot(url.path) }
            names.append(probe.lastPathComponent)
            probe.deleteLastPathComponent()
        }
        // Foundation leaves some symlinked parents unresolved when the child is absent.
        guard let raw = realpath(probe.path, nil) else { throw ProfileLocationError.unavailable(probe.path) }
        defer { free(raw) }
        resolvedPath = String(cString: raw)
        var chain: [FileID] = []
        var ancestor = resolvedPath
        while true {
            guard lstat(ancestor, &status) == 0 else { throw ProfileLocationError.unavailable(ancestor) }
            chain.append(FileID(status))
            if ancestor == "/" { break }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        existing = chain
        missing = Self.comparable(names.reversed(), under: resolvedPath)
    }

    /// Reuses this directory's resolved ancestors, so a set of siblings costs one probe each.
    func appending(_ relativePath: String) throws -> Self {
        let names = relativePath.split(separator: "/").map(String.init)
        guard missing.isEmpty else {
            return Self(existing: existing, missing: missing + Self.comparable(names, under: resolvedPath), resolvedPath: resolvedPath)
        }
        var chain = existing
        var path = resolvedPath
        for (index, name) in names.enumerated() {
            let child = (path as NSString).appendingPathComponent(name)
            var status = stat()
            if lstat(child, &status) != 0 {
                guard errno == ENOENT else { throw ProfileLocationError.unavailable(child) }
                return Self(existing: chain, missing: Self.comparable(Array(names[index...]), under: path), resolvedPath: path)
            }
            if status.st_mode & S_IFMT == S_IFLNK {
                return try Self(URL(fileURLWithPath: ([resolvedPath] + names).joined(separator: "/")))
            }
            chain.insert(FileID(status), at: 0)
            path = child
        }
        return Self(existing: chain, missing: [], resolvedPath: path)
    }

    /// Whether `other` is this location or lies below it.
    func contains(_ other: Self) -> Bool {
        guard let nearest = existing.first else { return false }
        if missing.isEmpty { return other.existing.contains(nearest) }
        return other.existing.first == nearest && other.missing.starts(with: missing)
    }

    /// Network volumes can change below a running process and do not honor local advisory locks.
    var isOnLocalVolume: Bool {
        var status = statfs()
        return statfs(resolvedPath, &status) == 0 && status.f_flags & UInt32(MNT_LOCAL) != 0
    }

    private init(existing: [FileID], missing: [String], resolvedPath: String) {
        self.existing = existing
        self.missing = missing
        self.resolvedPath = resolvedPath
    }

    /// `String` equality already ignores Unicode composition; case follows the volume.
    private static func comparable(_ names: [String], under directory: String) -> [String] {
        guard !names.isEmpty, pathconf(directory, _PC_CASE_SENSITIVE) != 1 else { return names }
        return names.map { $0.folding(options: .caseInsensitive, locale: nil) }
    }
}
