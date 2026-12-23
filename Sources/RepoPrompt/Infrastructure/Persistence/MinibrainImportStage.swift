import Darwin
import Foundation
import RepoPromptPersistence
import RepoPromptProcess
import RepoPromptShared

extension MinibrainProfileImporter {
    /// The private directory in which a new profile is assembled. Every file in it must have been put
    /// there through this type, which `verify` checks before the profile is published.
    final class Stage {
        let payload: URL
        let scratch: URL
        private(set) var written = Set<String>()
        private var directories = Set<String>()

        init(transaction: URL) throws {
            payload = transaction.appendingPathComponent("payload", isDirectory: true)
            scratch = transaction.appendingPathComponent("scratch", isDirectory: true)
            for directory in [payload, scratch] {
                try MinibrainProfileAdmission.makePrivateDirectory(directory)
            }
        }

        /// A private tree within scratch.
        init(scratch root: URL) throws {
            payload = root
            scratch = root
            try MinibrainProfileAdmission.makePrivateDirectory(root)
        }

        /// The location for a file that the caller is about to create.
        func url(_ relative: String) throws -> URL {
            written.insert(relative)
            return try directory((relative as NSString).deletingLastPathComponent).appendingPathComponent((relative as NSString).lastPathComponent)
        }

        func write(_ data: Data, to relative: String) throws {
            try MinibrainSourceTree.write(data, to: url(relative))
        }

        @discardableResult
        func directory(_ relative: String) throws -> URL {
            guard !relative.isEmpty else { return payload }
            let url = payload.appendingPathComponent(relative, isDirectory: true)
            if directories.insert(relative).inserted {
                try directory((relative as NSString).deletingLastPathComponent)
                try MinibrainProfileAdmission.makePrivateDirectory(url)
            }
            return url
        }

        /// Takes over the files that a store wrote into `relative` and rewrites each group among them.
        func rewriteOracleGroups(in relative: String, _ transform: (Data) throws -> Data) throws -> Int {
            var groups = 0
            for file in try files(below: relative) {
                let url = payload.appendingPathComponent(file)
                let data = try Data(contentsOf: url)
                let isGroup = file.hasPrefix(relative + "/groups/")
                if isGroup { groups += 1 }
                // Written again even when unchanged, so that every file is private and flushed.
                try FileManager.default.removeItem(at: url)
                try write(isGroup ? transform(data) : data, to: file)
            }
            return groups
        }

        func size(of relative: String) throws -> Int64? {
            var status = stat()
            guard written.contains(relative), lstat(payload.appendingPathComponent(relative).path, &status) == 0,
                  status.st_mode & S_IFMT == S_IFREG else { return nil }
            return status.st_size
        }

        func verify() throws {
            let found = try files(below: "")
            guard Set(found) == written, found.count == written.count else { throw MinibrainImportFailure.incomplete }
        }

        /// Every file has been flushed already. This flushes the directories that name them.
        func synchronize() throws {
            for relative in directories.union([""]) {
                try MinibrainProfileAdmission.synchronize(relative.isEmpty ? payload : payload.appendingPathComponent(relative))
            }
        }

        private func files(below relative: String) throws -> [String] {
            let root = relative.isEmpty ? payload : payload.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: root.path) else { return [] }
            return try FileManager.default.subpathsOfDirectory(atPath: root.path).compactMap { path in
                let name = relative.isEmpty ? path : relative + "/" + path
                var status = stat()
                guard lstat(payload.appendingPathComponent(name).path, &status) == 0 else { throw MinibrainImportFailure.incomplete }
                switch status.st_mode & S_IFMT {
                case S_IFDIR:
                    directories.insert(name)
                    return nil
                case S_IFREG: return name
                default: throw MinibrainImportFailure.incomplete
                }
            }
        }
    }

    /// Folders that belong to RepoPrompt CE: its own state, and the checkouts it created.
    struct ForeignFolders {
        private let plan: MinibrainImportPlan
        private let roots: [URL]
        private let container: String

        init(_ plan: MinibrainImportPlan) {
            self.plan = plan
            let source = plan.source.locations
            roots = [source.applicationSupportRoot, source.savedPromptsRoot].map { $0.resolvingSymlinksInPath() }
            container = source.identity.worktreeContainerDirectoryName
        }

        /// A folder counts wherever it is reached from, including through a link.
        func contains(_ path: String) -> Bool {
            let folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            return [folder.standardizedFileURL, plan.resolved(folder)].contains { candidate in
                candidate.pathComponents.contains(container) || roots.contains { MinibrainImportPlanBuilder.contains($0, candidate) }
            }
        }
    }
}

extension MinibrainImportFailure.Blocker {
    init(_ finding: RunningProductScan.Finding) {
        let detail = switch finding.reason {
        case .product: ""
        case let .writing(file): " is writing to \(file)"
        case .unidentified: " could not be identified"
        case .hidesFiles: " hides which files it has open"
        }
        self.init(pid: finding.pid, path: finding.path.isEmpty ? "Unknown process" : finding.path, detail: detail)
    }
}
