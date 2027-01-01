import Darwin
import Foundation
import RepoPromptDomainRuntime
import RepoPromptFoundation
import RepoPromptWorkspaceCore

/// A saved workspace and its project folders have independent lifetimes.
/// Keep saved records for recovery while admitting opens against current filesystem evidence.
enum WorkspaceOpeningAvailability: LocalizedError, Equatable {
    case available
    case documentUnavailable
    case foldersUnavailable

    struct Target: Hashable {
        let folders: [String]
        let requiresFolder: Bool
        let document: URL?

        init(folders: [String], document: URL? = nil) {
            self.folders = StandardizedPath.canonicalWorkspaceRootPaths(folders)
            requiresFolder = !folders.isEmpty
            self.document = document
        }

        init(_ snapshot: DomainWorkspaceSnapshot) {
            self.init(
                folders: snapshot.document.metadata.loadableRepoPaths,
                document: snapshot.document.fileURL
            )
        }
    }

    var errorDescription: String? {
        switch self {
        case .available: nil
        case .documentUnavailable: "This workspace is unavailable. Choose another workspace or restore it in Manage Workspaces."
        case .foldersUnavailable: "This workspace’s folders are unavailable. Reconnect a folder or choose another workspace."
        }
    }

    static func canOpenDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && access(path, R_OK | X_OK) == 0
    }

    /// A permission or transient I/O failure is not evidence that a root moved.
    static func isMissingFolder(_ rawPath: String) -> Bool {
        guard let path = StandardizedPath.canonicalWorkspaceRootPath(rawPath) else { return false }
        var info = stat()
        guard stat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR }
        return info.st_mode & S_IFMT != S_IFDIR
    }

    /// The first folder that is gone while its disk is there. A folder on a disconnected drive hasn't moved.
    static func firstMissingFolder(in paths: [String], volumes: String = "/Volumes") async -> String? {
        await Task.detached(priority: .userInitiated) {
            paths.first { isMissingFolder($0) && isOnReachableDisk($0, volumes: volumes) }
        }.value
    }

    /// Judges the nearest part of the path that still exists. False when unsure, as for a link that leads nowhere.
    private static func isOnReachableDisk(_ rawPath: String, volumes: String) -> Bool {
        guard var path = StandardizedPath.canonicalWorkspaceRootPath(rawPath) else { return false }
        var entry = stat(), mounts = stat()
        while path.count > 1, lstat(path, &entry) != 0 {
            path = (path as NSString).deletingLastPathComponent
        }
        guard let existing = realpath(path, nil) else { return false }
        defer { free(existing) }
        guard let volumesFolder = realpath(volumes, nil) else { return false }
        defer { free(volumesFolder) }
        guard stat(existing, &entry) == 0, stat(volumesFolder, &mounts) == 0 else { return false }
        // A mounted drive is a device of its own. An unmounted one can leave an ordinary folder behind.
        let isUnderVolumes = (String(cString: existing) + "/").hasPrefix(String(cString: volumesFolder) + "/")
        return !isUnderVolumes || entry.st_dev != mounts.st_dev
    }

    static func requireAvailable(_ snapshot: DomainWorkspaceSnapshot) async throws {
        guard snapshot.health.acceptsMutations else { throw documentUnavailable }
        let availability = try await inspect(Target(snapshot))
        if availability != .available { throw availability }
    }

    static func inspect(_ target: Target) async throws -> Self {
        let results = try await inspect(Set([target]))
        return results[target] ?? .documentUnavailable
    }

    static func inspect(_ targets: Set<Target>) async throws -> [Target: Self] {
        try Task.checkCancellation()
        return try await CancellableProbe.run { completion in
            Task.detached(priority: .utility) {
                var folderAvailability: [String: Bool] = [:]
                var results: [Target: Self] = [:]
                for target in targets {
                    if Task.isCancelled {
                        completion(.failure(CancellationError()))
                        return
                    }
                    if let document = target.document {
                        // URL resource values can survive removal on an existing URL instance.
                        let currentURL = URL(fileURLWithPath: document.path).resolvingSymlinksInPath()
                        let values = try? currentURL.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey])
                        guard values?.isRegularFile == true, values?.isReadable == true else {
                            results[target] = .documentUnavailable
                            continue
                        }
                    }
                    let hasFolder = target.folders.contains { path in
                        if let available = folderAvailability[path] { return available }
                        let directory = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
                        let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isReadableKey])
                        let available = values?.isDirectory == true && values?.isReadable == true
                        folderAvailability[path] = available
                        return available
                    }
                    results[target] = !target.requiresFolder || hasFolder ? .available : .foldersUnavailable
                }
                completion(.success(results))
            }
        }
    }
}
