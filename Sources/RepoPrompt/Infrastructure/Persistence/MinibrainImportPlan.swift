import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptSecureStorage
import RepoPromptShared

/// Where an import reads from. The state directory is always RepoPrompt CE's. The preferences come
/// from exactly one domain, which the user picks.
struct MinibrainImportSource {
    let locations: AppProfileLocations
    let domain: String
    let preferences: [String: Any]
    /// Folders outside the state directory that the user agreed to read.
    var confirmedFolders: Set<URL> = []

    /// Domains that builds of RepoPrompt CE have used, current one first.
    static func domains(for destination: MCPFilesystemIdentity) -> [String] {
        let release = MCPFilesystemIdentity.repoPromptCE(.release)
        return [release.launchBundleIdentifier, release.preferencesDomain, destination.releaseCounterpart.preferencesDomain]
    }

    static func locations(for destination: AppProfileLocations) -> AppProfileLocations {
        AppProfileLocations(identity: .repoPromptCE(.release), homeDirectory: destination.homeDirectory)
    }

    /// Probe only the CE state root. Use a new tree each time: a tree caches even a missing entry.
    static func stateExists(for destination: AppProfileLocations) throws -> Bool {
        try MinibrainSourceTree(root: locations(for: destination).applicationSupportRoot).exists("")
    }

    /// A hint about where to look. It is never followed before the user confirms the folder.
    func customFolder() throws -> URL? {
        guard let path = preferences[locations.identity.customStoragePreferenceKey] as? String, !path.isEmpty else { return nil }
        guard DomainWorkspaceCapture.isPlainAbsolutePath(path) else { throw MinibrainImportFailure.unsafeLocation(path) }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }
}

/// Everything an import will do, decided before anything is written.
struct MinibrainImportPlan {
    struct Workspace {
        let id: UUID
        let name: String
        let isSystem: Bool
        let isHidden: Bool
        /// Kept only for recovery, beside the workspace it was merged into. Both can hold the same conversations.
        let isConsolidated: Bool
        let fileURL: URL
        let tree: MinibrainSourceTree
        /// The workspace directory within `tree`.
        let directory: String
        let destinationName: String
        let journal: String?
    }

    struct File {
        enum Content {
            case verbatim, attachment
            case workspace(Int), session(UUID, workspace: Int), chat(UUID, workspace: Int)
            case windows, settings
        }

        let tree: MinibrainSourceTree
        let source: String
        /// Within the new state directory.
        let destination: String
        let content: Content
        let bytes: Int64
    }

    let source: MinibrainImportSource
    let state: MinibrainSourceTree
    /// Every tree that is read, including `state`.
    let trees: [MinibrainSourceTree]
    let workspaces: [Workspace]
    let files: [File]
    let oracleFiles: [String]
    let databases: [String]
    let omissions: [MinibrainImportReport.Omission]
    let requiredBytes: Int64
    let pendingPreferences: [String: MinibrainProfileReceipt.PreferenceValue]

    /// The folders that were there to be read.
    var readRoots: [URL] {
        trees.filter { !$0.isAbsent }.map(\.root)
    }

    /// `location` without links on the way. Nothing in a folder that was missing is looked at, even if it
    /// comes back, so such a location stays as it is recorded.
    func resolved(_ location: URL) -> URL {
        trees.contains { $0.isAbsent && MinibrainImportPlanBuilder.contains($0.root, location) }
            ? location.standardizedFileURL : location.resolvingSymlinksInPath()
    }

    /// The folders as they are recorded, and as they are named without links on the way.
    func spellings(_ folders: [URL]) -> [URL] {
        folders + folders.map(resolved)
    }

    var conversationCount: Int {
        files.count { if case .session = $0.content { true } else { false } }
    }
}

enum MinibrainImportFailure: Error, Equatable, LocalizedError {
    case noSource(String)
    case running([Blocker])
    case unreadable(String)
    case unsupportedVersion(String, Int)
    case conflicting(String)
    case diverged(String)
    case unsafeLocation(String)
    case insideDestination(String)
    case ambiguousHistory(String)
    case insufficientSpace(required: Int64, available: Int64)
    case preferencesChanged(String)
    case preferencesUnavailable(String)
    case preferenceConflict([String])
    case incomplete

    struct Blocker: Equatable {
        let pid: Int32
        let path: String
        let detail: String
    }

    var errorDescription: String? {
        switch self {
        case let .noSource(path): "No RepoPrompt CE data was found at \(path)."
        case let .running(blockers):
            "These processes could change the data while it is copied. Quit them, then check again:\n\n"
                + blockers.prefix(8).map { "\($0.path) (PID \($0.pid))\($0.detail)" }.joined(separator: "\n")
                + (blockers.count > 8 ? "\nand \(blockers.count - 8) more" : "")
        case let .unreadable(path): "\(path) is damaged or incomplete. Restore it from a backup, then retry."
        case let .unsupportedVersion(path, version): "\(path) uses format \(version), which this version cannot import."
        case let .conflicting(path): "\(path) disagrees with another record about which workspace or conversation it belongs to."
        case let .diverged(path):
            "\(path) differs from the unsaved version RepoPrompt CE holds. Open that workspace in RepoPrompt CE and settle which one to keep, quit it, then retry."
        case let .unsafeLocation(path): "A workspace is recorded at \(path), which is not a plain location on this Mac."
        case let .insideDestination(path): "\(path) overlaps the folder this app is about to create."
        case let .ambiguousHistory(path): "\(path) has conversations, but no workspace document says what they belong to."
        case let .insufficientSpace(required, available):
            "The copy needs \(Self.size(required)), but only \(Self.size(available)) is available. Free some space, then retry."
        case let .preferencesChanged(domain): "The settings in \(domain) changed during the copy. Quit the app that uses them, then retry."
        case let .preferencesUnavailable(domain): "The settings in \(domain) could not be saved and read back."
        case let .preferenceConflict(keys): "These settings already have different values: \(keys.joined(separator: ", "))."
        case .incomplete: "The copy did not contain everything it should."
        }
    }

    /// Names the file in errors that only describe its content.
    static func explaining<T>(_ path: String, _ body: () throws -> T) throws -> T {
        do { return try body() } catch let error as DomainWorkspaceCapture.Failure {
            switch error {
            case .unreadable: throw Self.unreadable(path)
            case let .unsupportedVersion(version): throw Self.unsupportedVersion(path, version)
            case .conflicting: throw Self.conflicting(path)
            case .diverged: throw Self.diverged(path)
            case let .unsafeLocation(location): throw Self.unsafeLocation(location)
            }
        } catch let error as MinibrainImportRecordTransform.RecordFailure {
            switch error {
            case .unreadable: throw Self.unreadable(path)
            case let .unsupportedVersion(version): throw Self.unsupportedVersion(path, version)
            case .conflicting: throw Self.conflicting(path)
            }
        }
    }

    private static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Paths

extension MinibrainImportPlanBuilder {
    /// Workspaces on a disk that is not connected look the same as deleted ones.
    static func requireMounted(_ folder: URL) throws {
        guard let volume = volume(of: folder) else { return }
        guard FileManager.default.fileExists(atPath: volume) else { throw MinibrainSourceTree.Failure.missing(volume) }
    }

    /// The startup disk usually does not tell `/volumes` from `/Volumes`.
    static func volume(of folder: URL) -> String? {
        let components = folder.pathComponents
        guard components.count > 2, components[1].caseInsensitiveCompare("Volumes") == .orderedSame else { return nil }
        return "/Volumes/" + components[2]
    }

    static func contains(_ folder: URL, _ url: URL) -> Bool {
        url.standardizedFileURL.pathComponents.starts(with: folder.standardizedFileURL.pathComponents)
    }

    static func relative(_ url: URL, in root: URL) -> String {
        url.standardizedFileURL.pathComponents.dropFirst(root.standardizedFileURL.pathComponents.count).joined(separator: "/")
    }

    static func join(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }

    static func identifier(_ name: String, prefix: String) -> UUID? {
        guard name.hasPrefix(prefix), name.hasSuffix(".json") else { return nil }
        return UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(5)))
    }
}
