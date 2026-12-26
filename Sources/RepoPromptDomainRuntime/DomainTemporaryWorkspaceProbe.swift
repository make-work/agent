import Darwin
import Foundation

/// Conservative disk evidence for catalog maintenance. No repository paths are opened or changed.
enum DomainTemporaryWorkspaceProbe {
    enum PathKind: Equatable {
        case absent, directory, regularFile, unknown
    }

    private static func absoluteComponents(_ path: String) -> [Substring]? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let components = path.split(separator: "/").filter { $0 != "." }
        // Do not fold `..` across a component that could be a symlink or not exist.
        return components.contains("..") ? nil : components
    }

    /// Match components, not prefixes. Darwin user temp dirs are var/folders/<bucket>/<id>/T.
    static func temporaryPath(_ raw: String) -> (path: String, root: String)? {
        guard let components = absoluteComponents(raw) else { return nil }
        let start = components.first == "private" ? 1 : 0
        let suffix = components.dropFirst(start)
        let rootCount: Int
        if suffix.first == "tmp", suffix.count > 1 {
            rootCount = start + 1
        } else if suffix.starts(with: ["var", "folders"]), suffix.count > 5, suffix.dropFirst(4).first == "T" {
            rootCount = start + 5
        } else {
            return nil
        }
        return ("/" + components.joined(separator: "/"), "/" + components.prefix(rootCount).joined(separator: "/"))
    }

    static func localFilePath(at url: URL) -> String? {
        guard url.isFileURL, url.baseURL == nil, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, url.port == nil,
              ["", "localhost"].contains(url.host(percentEncoded: false) ?? "") else { return nil }
        return url.path(percentEncoded: false)
    }

    static func pathKind(at url: URL) -> PathKind {
        guard let path = localFilePath(at: url) else { return .unknown }
        return pathKind(at: path)
    }

    static func pathKind(at path: String) -> PathKind {
        guard var components = absoluteComponents(path), let first = components.first else { return .unknown }
        // Only the two root-owned macOS aliases may be followed, and only to their expected targets.
        if first == "tmp" || first == "var" {
            let alias = "/" + String(first)
            var status = stat()
            guard lstat(alias, &status) == 0 else { return .unknown }
            if status.st_mode & S_IFMT == S_IFLNK {
                guard status.st_uid == 0, let resolved = realpath(alias, nil) else { return .unknown }
                defer { free(resolved) }
                guard String(cString: resolved) == "/private" + alias else { return .unknown }
                components.insert("private", at: 0)
            }
        }
        var parent = ""
        for (index, component) in components.enumerated() {
            let child = parent + "/" + String(component)
            var status = stat()
            guard lstat(child, &status) == 0 else {
                return errno == ENOENT && access(parent.isEmpty ? "/" : parent, R_OK | X_OK) == 0 ? .absent : .unknown
            }
            switch status.st_mode & S_IFMT {
            case S_IFDIR:
                parent = child
            case S_IFREG where index == components.count - 1:
                return .regularFile
            default:
                return .unknown
            }
        }
        return .directory
    }

    static func repositoryRootsAreAbsent(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        // Classify the entire set first; mixed temp/user workspaces never need disk probes.
        let temporary = paths.compactMap(temporaryPath)
        return temporary.count == paths.count && temporary.allSatisfy {
            pathKind(at: $0.root) == .directory && pathKind(at: $0.path) == .absent
        }
    }

    /// No unsent text, no agent sessions and no Oracle chats. Grouped Oracle lanes are chat files too.
    static func hasNoUserContent(in workspaceDirectory: URL) -> Bool {
        guard pathKind(at: workspaceDirectory.appendingPathComponent(DomainWorkspaceStoragePath.unsentTextFilename)) == .absent else { return false }
        return [("AgentSessions", "AgentSession-"), ("Chats", "ChatSession-")].allSatisfy { folderName, prefix in
            let folder = workspaceDirectory.appendingPathComponent(folderName, isDirectory: true)
            switch pathKind(at: folder) {
            case .absent:
                return true
            case .directory:
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
                // Treat malformed session filenames as evidence too. Do not follow symlinks, even
                // in entries that are not session JSON (the directory may be mid-migration).
                return names.allSatisfy { name in
                    guard !name.hasPrefix(prefix) else { return false }
                    let kind = pathKind(at: folder.appendingPathComponent(name))
                    return kind == .regularFile || kind == .directory
                }
            case .regularFile, .unknown:
                return false
            }
        }
    }
}
