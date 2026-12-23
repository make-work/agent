import CryptoKit
import Darwin
import Foundation

/// Reads one directory tree that belongs to another product, and proves afterwards that nothing in
/// it changed. Every path component is opened without following links, and a file that is only
/// available in the cloud is refused before it is opened. Nothing here can write to the tree.
package final class MinibrainSourceTree {
    package enum Failure: Error, Equatable, LocalizedError {
        case missing(String), unsafe(String), notDownloaded(String), collision(String)
        case changed(String), unavailable(String, code: Int32), outOfSpace

        package var errorDescription: String? {
            switch self {
            case let .missing(path): "\(path) does not exist."
            case let .unsafe(path): "\(path) is a link, a shared or special file, or belongs to another user."
            case let .notDownloaded(path): "\(path) is stored in the cloud. Download it to this Mac, then retry."
            case let .collision(path): "\(path) has two entries whose names differ only in case or accents."
            case let .changed(path): "\(path) changed during the copy. Quit everything that uses it, then retry."
            case let .unavailable(path, code): "\(path) could not be read: \(String(cString: strerror(code)))."
            case .outOfSpace: "This Mac ran out of space during the copy. Free some space, then retry."
            }
        }
    }

    package struct Stamp: Equatable {
        package let device: Int32
        package let inode: UInt64
        package let mode: UInt16
        package let links: UInt16
        package let owner: UInt32
        package let flags: UInt32
        package let size: Int64
        let modified: [Int]
        let changed: [Int]

        init(_ status: stat) {
            device = status.st_dev
            inode = status.st_ino
            mode = status.st_mode
            links = status.st_nlink
            owner = status.st_uid
            flags = status.st_flags
            size = status.st_size
            modified = [status.st_mtimespec.tv_sec, status.st_mtimespec.tv_nsec]
            changed = [status.st_ctimespec.tv_sec, status.st_ctimespec.tv_nsec]
        }

        package var isDirectory: Bool {
            mode & S_IFMT == S_IFDIR
        }

        package var isRegularFile: Bool {
            mode & S_IFMT == S_IFREG
        }
    }

    package let root: URL
    private let fileFlags: (String, UInt32) -> UInt32
    private let checkCancellation: () throws -> Void
    /// Nil records that nothing existed at the path.
    private var stamps: [String: Stamp?] = [:]
    private var listings: [String: [String]] = [:]
    package private(set) var bytesRead: Int64 = 0

    /// `fileFlags` returns the flags to trust for a path. Tests use it to simulate a cloud file.
    package init(
        root: URL,
        fileFlags: @escaping (String, UInt32) -> UInt32 = { $1 },
        checkCancellation: @escaping () throws -> Void = {}
    ) {
        self.root = root.standardizedFileURL
        self.fileFlags = fileFlags
        self.checkCancellation = checkCancellation
    }

    // MARK: - Reading

    package func exists(_ relative: String) throws -> Bool {
        try stamp(relative) != nil
    }

    /// Whether the root was looked for and nothing was there. From then on nothing below it is looked
    /// at, even if it comes back, and `verify` reports that it did.
    package var isAbsent: Bool {
        if case .some(.none) = stamps[""] { true } else { false }
    }

    /// Nil when nothing is there. The answer, including absence, is part of what `verify` checks.
    package func stamp(_ relative: String) throws -> Stamp? {
        if let known = stamps[relative] { return known }
        if isAbsent { return nil }
        let current = try inspect(relative)
        stamps[relative] = .some(current)
        return current
    }

    /// Sorted names in a directory, or none when it does not exist.
    package func names(in relative: String) throws -> [String] {
        guard let stamp = try stamp(relative) else { return [] }
        guard stamp.isDirectory else { throw Failure.unsafe(path(relative)) }
        if let known = listings[relative] { return known }
        let names = try list(relative)
        guard Set(names.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count == names.count else {
            throw Failure.collision(path(relative))
        }
        listings[relative] = names
        return names
    }

    package func read(_ relative: String) throws -> Data {
        var data = Data()
        try stream(relative) { data.append($0) }
        return data
    }

    /// Copies one file into a new private file and returns the SHA-256 of what was copied.
    @discardableResult
    package func copy(_ relative: String, to destination: URL) throws -> Data {
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Self.writeFailure(destination) }
        defer { close(output) }
        var hash = SHA256()
        try stream(relative) { chunk in
            hash.update(data: chunk)
            try Self.write(chunk, to: output, at: destination)
        }
        guard fsync(output) == 0 else { throw Self.writeFailure(destination) }
        return Data(hash.finalize())
    }

    package func digest(_ relative: String) throws -> Data {
        var hash = SHA256()
        try stream(relative) { hash.update(data: $0) }
        return Data(hash.finalize())
    }

    /// Everything looked at so far is still exactly as it was, and nothing was added beside it.
    package func verify() throws {
        for (relative, expected) in stamps {
            try checkCancellation()
            let current = try inspect(relative)
            // A directory's times also move when Finder writes its own file there. Names are compared below.
            let unchanged = expected?.isDirectory == true
                ? current?.isDirectory == true && current?.inode == expected?.inode
                && current?.device == expected?.device && current?.mode == expected?.mode
                : current == expected
            guard unchanged else { throw Failure.changed(path(relative)) }
        }
        for (relative, expected) in listings {
            try checkCancellation()
            guard try list(relative) == expected else { throw Failure.changed(path(relative)) }
        }
    }

    package func path(_ relative: String) -> String {
        relative.isEmpty ? root.path : root.path + "/" + relative
    }

    // MARK: - Writing private output

    package static func write(_ data: Data, to url: URL) throws {
        let output = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw writeFailure(url) }
        defer { close(output) }
        try write(data, to: output, at: url)
        guard fsync(output) == 0 else { throw writeFailure(url) }
    }

    private static func write(_ data: Data, to output: Int32, at url: URL) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(output, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw writeFailure(url) }
                offset += count
            }
        }
    }

    private static func writeFailure(_ url: URL) -> Failure {
        [ENOSPC, EDQUOT].contains(errno) ? .outOfSpace : .unavailable(url.path, code: errno)
    }

    // MARK: - Descriptors

    private func stream(_ relative: String, _ body: (Data) throws -> Void) throws {
        guard let expected = try stamp(relative) else { throw Failure.missing(path(relative)) }
        guard expected.isRegularFile else { throw Failure.unsafe(path(relative)) }
        let file = try withParent(of: relative) { parent, name in
            openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        // It was there when the file was inspected.
        guard file >= 0 else { throw errno == ENOENT ? Failure.changed(path(relative)) : Failure.unavailable(path(relative), code: errno) }
        defer { close(file) }
        try requireUnchanged(file, expected, relative)
        var remaining = expected.size
        var buffer = Data(count: Int(min(max(expected.size, 1), 1 << 20)))
        while true {
            try checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw Failure.unavailable(path(relative), code: errno) }
            if count == 0 { break }
            bytesRead += Int64(count)
            remaining -= Int64(count)
            guard remaining >= 0 else { throw Failure.changed(path(relative)) }
            try body(buffer.prefix(count))
        }
        guard remaining == 0 else { throw Failure.changed(path(relative)) }
        try requireUnchanged(file, expected, relative)
    }

    private func requireUnchanged(_ descriptor: Int32, _ expected: Stamp, _ relative: String) throws {
        var status = Darwin.stat()
        guard fstat(descriptor, &status) == 0, Stamp(status) == expected else { throw Failure.changed(path(relative)) }
    }

    private func inspect(_ relative: String) throws -> Stamp? {
        do {
            return try withParent(of: relative) { parent, name in
                var status = Darwin.stat()
                guard fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { return nil }
                    throw Failure.unavailable(path(relative), code: errno)
                }
                try requireSafe(status, path(relative))
                return Stamp(status)
            }
        } catch Failure.missing {
            return nil
        }
    }

    private func requireSafe(_ status: stat, _ path: String) throws {
        let kind = status.st_mode & S_IFMT
        guard kind == S_IFDIR || (kind == S_IFREG && status.st_nlink == 1), status.st_uid == getuid() else {
            throw Failure.unsafe(path)
        }
        guard fileFlags(path, status.st_flags) & UInt32(SF_DATALESS) == 0 else { throw Failure.notDownloaded(path) }
    }

    private func list(_ relative: String) throws -> [String] {
        let descriptor = try withParent(of: relative) { parent, name in
            openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0, let stream = fdopendir(descriptor) else {
            let code = errno
            if descriptor >= 0 { close(descriptor) }
            throw Failure.unavailable(path(relative), code: code)
        }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingCString: $0) }
            }
            guard let name else { throw Failure.unsafe(path(relative)) }
            if ![".", "..", ".DS_Store"].contains(name) { names.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw Failure.unavailable(path(relative), code: errno) }
        return names.sorted()
    }

    /// Opens each directory above `relative` in turn, starting at the volume root.
    private func withParent<T>(of relative: String, _ body: (Int32, String) throws -> T) throws -> T {
        let inside = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard relative.isEmpty || !inside.contains(where: { ["", ".", ".."].contains($0) }) else { throw Failure.unsafe(path(relative)) }
        var above = root.pathComponents.dropFirst().map(\.self)
        // macOS itself links these to /private.
        if let first = above.first, ["var", "tmp", "etc"].contains(first) { above.insert("private", at: 0) }
        let ownedFrom = above.count - 1
        let components = above + (relative.isEmpty ? [] : inside)
        guard let name = components.last else { throw Failure.unsafe(root.path) }
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(parent) }
        for (index, component) in components.dropLast().enumerated() {
            let location = "/" + components.prefix(index + 1).joined(separator: "/")
            var status = Darwin.stat()
            guard fstatat(parent, component, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw errno == ENOENT ? Failure.missing(location) : Failure.unavailable(location, code: errno)
            }
            if index >= ownedFrom { try requireSafe(status, location) }
            guard status.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafe(location) }
            guard fileFlags(location, status.st_flags) & UInt32(SF_DATALESS) == 0 else { throw Failure.notDownloaded(location) }
            let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw Failure.unavailable(location, code: errno) }
            close(parent)
            parent = next
        }
        return try body(parent, name)
    }
}
