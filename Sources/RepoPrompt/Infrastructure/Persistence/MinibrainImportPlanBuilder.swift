import Foundation
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptShared

/// Takes stock of a closed RepoPrompt CE profile without writing anywhere. Whatever is not listed
/// here by name stays behind.
struct MinibrainImportPlanBuilder {
    enum Outcome {
        /// Workspaces live in these folders. Nothing in them has been looked at yet.
        case needsConfirmation([URL])
        case ready(MinibrainImportPlan)
    }

    let source: MinibrainImportSource
    let destination: AppProfileLocations
    let destinationPreferences: [String: Any]
    /// The user settled a conflict in favor of what the new profile's domain already holds.
    let keepsExistingPreferences: Bool
    var fileFlags: (String, UInt32) -> UInt32 = { $1 }
    var checkCancellation: () throws -> Void = {}

    private var trees: [URL: MinibrainSourceTree] = [:]
    private var files: [MinibrainImportPlan.File] = []
    private var omissions: [MinibrainImportReport.Omission] = []
    private var destinations = Set<String>()
    private var customFolder: URL?

    init(
        source: MinibrainImportSource, destination: AppProfileLocations, destinationPreferences: [String: Any], keepsExistingPreferences: Bool = false,
        fileFlags: @escaping (String, UInt32) -> UInt32 = { $1 }, checkCancellation: @escaping () throws -> Void = {}
    ) {
        self.source = source
        self.destination = destination
        self.destinationPreferences = destinationPreferences
        self.keepsExistingPreferences = keepsExistingPreferences
        self.fileFlags = fileFlags
        self.checkCancellation = checkCancellation
    }

    static func runtimeDirectory(_ locations: AppProfileLocations) -> String {
        DomainPersistenceCoordinator.runtimeDirectoryName(profileIdentifier: locations.profileIdentifier)
    }

    mutating func build() throws -> Outcome {
        let state = tree(source.locations.applicationSupportRoot)
        guard try state.exists("") else { throw MinibrainImportFailure.noSource(state.root.path) }
        try requireSeparate(state.root)
        customFolder = try source.customFolder()

        // Records first: they say which folders hold workspaces.
        let runtime = Self.runtimeDirectory(source.locations)
        let journals = try Self.readJournals(state, runtime)
        let catalog: DomainWorkspaceCapture.Catalog
        switch try readCatalog(state, runtime) {
        case let .needsConfirmation(folder): return .needsConfirmation([folder])
        case let .found(found): catalog = found
        }
        let deleted = try catalog.deletedIDs.union(Self.readTombstones(state, runtime))
        var documents = catalog.documents
        for (id, journal) in journals where documents[id] == nil {
            documents[id] = journal.record.fileURL
        }
        documents = documents.filter { !deleted.contains($0.key) }

        var outside: [URL: URL] = [:]
        for url in documents.values {
            let directory = url.deletingLastPathComponent().standardizedFileURL
            guard url.lastPathComponent == "workspace.json" else { throw MinibrainImportFailure.unreadable(url.path) }
            if Self.contains(state.root, directory) { continue }
            outside[directory] = customFolder.flatMap { Self.contains($0, directory) ? $0 : nil } ?? directory
        }
        let unconfirmed = Set(outside.values).subtracting(source.confirmedFolders).filter { !isGone($0) }
        guard unconfirmed.isEmpty else { return .needsConfirmation(unconfirmed.sorted { $0.path < $1.path }) }
        for folder in Set(outside.values) {
            try requireSeparate(folder)
            try Self.requireMounted(folder)
        }

        var workspaces: [MinibrainImportPlan.Workspace] = []
        var directories: [[UInt64]: UUID] = [:]
        for (id, url) in documents.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try checkCancellation()
            let directory = url.deletingLastPathComponent().standardizedFileURL
            let tree = tree(outside[directory] ?? state.root)
            let relative = Self.relative(directory, in: tree.root)
            let stamp = try tree.stamp(relative)
            guard let workspace = try workspace(id, url, tree, relative, journals[id], state) else { continue }
            if let stamp {
                guard directories.updateValue(id, forKey: [UInt64(UInt32(bitPattern: stamp.device)), stamp.inode]) == nil else {
                    throw MinibrainImportFailure.conflicting(tree.path(relative))
                }
            } else if outside[directory] != nil {
                // The journal kept the document, but conversations were only ever in the folder.
                omit("Workspaces/\(workspace.destinationName): conversations", .unavailable)
            }
            workspaces.append(workspace)
            try addWorkspaceFiles(workspace, index: workspaces.count - 1)
        }
        try noteAbandonedWorkspaces(workspaces)

        try addStateFiles(state)
        let prompts = tree(source.locations.savedPromptsRoot)
        for name in ["SavedPrompts.json", "ContextBuilderPrompts.json"] {
            try addOptional(prompts, name, to: "SavedPrompts/" + name)
        }
        let oracle = try ["groups", "artifacts", "transactions"].flatMap { directory in
            try state.names(in: runtime + "/oracle/" + directory).map { "\(runtime)/oracle/\(directory)/\($0)" }
        } + [runtime + "/oracle/index.json"].filter(state.exists)
        let databases = try ["Overseer/continuity.sqlite", "Overseer/link-activity.sqlite"].filter(state.exists)

        return try .ready(MinibrainImportPlan(
            source: source, state: state, trees: Array(trees.values), workspaces: workspaces, files: files,
            oracleFiles: oracle, databases: databases, omissions: omissions,
            requiredBytes: requiredBytes(state, oracle: oracle, databases: databases),
            pendingPreferences: MinibrainImportPreferences.missing(
                from: source.preferences, in: destinationPreferences, keepsExisting: keepsExistingPreferences
            )
        ))
    }

    // MARK: - Records

    private enum CatalogOutcome { case needsConfirmation(URL), found(DomainWorkspaceCapture.Catalog) }

    /// A valid catalog is the authority. The older index counts only when there is no catalog at all.
    private mutating func readCatalog(_ state: MinibrainSourceTree, _ runtime: String) throws -> CatalogOutcome {
        let catalog = runtime + "/" + DomainWorkspaceCapture.catalogFileName
        if try state.exists(catalog) {
            return try .found(Self.record(state, catalog, DomainWorkspaceCapture.catalog))
        }
        let folder = customFolder ?? source.locations.workspaceRoot
        let isOutside = !Self.contains(state.root, folder)
        if isOutside, !source.confirmedFolders.contains(folder) { return .needsConfirmation(folder) }
        if isOutside {
            try requireSeparate(folder)
            try Self.requireMounted(folder)
        }
        let tree = isOutside ? tree(folder) : state
        let index = (isOutside ? "" : Self.relative(folder, in: state.root) + "/") + DomainWorkspaceCapture.legacyIndexFileName
        guard try tree.exists(index) else { return .found(.empty) }
        return try .found(Self.record(tree, index) { try DomainWorkspaceCapture.legacyIndex($0, workspaceRoot: folder) })
    }

    // MARK: - Workspaces

    private mutating func workspace(
        _ id: UUID, _ url: URL, _ tree: MinibrainSourceTree, _ directory: String,
        _ journal: (path: String, record: DomainWorkspaceCapture.Journal)?, _ state: MinibrainSourceTree
    ) throws -> MinibrainImportPlan.Workspace? {
        guard let document = try Self.document(id: id, url: url, tree: tree, directory: directory, journal: journal?.record) else {
            // Losing a stale row is harmless. Losing the conversations beside it is not.
            let history = try ["AgentSessions", "Chats"].contains { try !tree.names(in: Self.join(directory, $0)).isEmpty }
            guard !history else { throw MinibrainImportFailure.ambiguousHistory(tree.path(directory)) }
            omissions.append(.init(item: id.uuidString, reason: .unavailable))
            return nil
        }
        let name = DomainWorkspaceStoragePath.directoryName(name: document.metadata.name, id: id)
        return .init(
            id: id, name: document.metadata.name, isSystem: document.metadata.isSystemWorkspace, isHidden: document.metadata.isHiddenInMenus,
            isConsolidated: document.metadata.consolidatedIntoWorkspaceID != nil,
            fileURL: url, tree: tree, directory: directory, destinationName: name, journal: journal?.path
        )
    }

    private mutating func addWorkspaceFiles(_ workspace: MinibrainImportPlan.Workspace, index: Int) throws {
        let (tree, root, target) = (workspace.tree, workspace.directory, "Workspaces/" + workspace.destinationName)
        // A document that exists only in the journal is written from there.
        let documentBytes = try tree.stamp(Self.join(root, "workspace.json"))?.size ?? 0
        try append(.init(
            tree: tree, source: Self.join(root, "workspace.json"), destination: target + "/workspace.json",
            content: .workspace(index), bytes: documentBytes
        ))
        for name in try tree.names(in: root) where name != "workspace.json" {
            let path = Self.join(root, name)
            switch name {
            case "AgentSessions":
                for entry in try tree.names(in: path) {
                    if let id = Self.identifier(entry, prefix: "AgentSession-") {
                        try add(tree, path + "/" + entry, to: "\(target)/\(name)/AgentSession-\(id.uuidString).json", .session(id, workspace: index))
                    } else if entry == "attachments" {
                        try addDirectory(tree, path + "/" + entry, to: "\(target)/\(name)/\(entry)")
                    } else {
                        omit("\(target)/\(name)/\(entry)", ["AgentSessionIndex.json", ".self-compact-recovery"].contains(entry) ? .notTransferred : .unrecognized)
                    }
                }
            case "Chats":
                for entry in try tree.names(in: path) {
                    guard let id = Self.identifier(entry, prefix: "ChatSession-") else {
                        omit("\(target)/\(name)/\(entry)", .unrecognized)
                        continue
                    }
                    try add(tree, path + "/" + entry, to: "\(target)/\(name)/ChatSession-\(id.uuidString).json", .chat(id, workspace: index))
                }
            case "agent_attachments": try addDirectory(tree, path, to: target + "/" + name)
            default: omit(target + "/" + name, ["_git_data", "Backups", "locks", "claims"].contains(name) ? .notTransferred : .unrecognized)
            }
        }
    }

    private mutating func noteAbandonedWorkspaces(_ workspaces: [MinibrainImportPlan.Workspace]) throws {
        for tree in trees.values.sorted(by: { $0.root.path < $1.root.path }) {
            let used = Set(workspaces.filter { $0.tree === tree }.map(\.directory))
            let parent = tree.root == source.locations.applicationSupportRoot.standardizedFileURL ? "Workspaces" : ""
            for name in try tree.names(in: parent) where name.hasPrefix("Workspace-") && !used.contains(Self.join(parent, name)) {
                omit("Workspaces/" + name, .unavailable)
            }
        }
    }

    // MARK: - Other state

    private mutating func addStateFiles(_ state: MinibrainSourceTree) throws {
        for name in try state.names(in: "") where !["Workspaces", "DomainRuntime", "Overseer"].contains(name) {
            switch name {
            case "Settings":
                try addNamed(["globalSettings.json"], in: name, state, .settings)
                for group in MinibrainImportRecordTransform.excludedSettings {
                    omit("Settings: " + group, .notTransferred)
                }
            case "Presets": try addNamed(["workflowPresets.json", "modelPresets.json"], in: name, state, .verbatim)
            case "Partitions":
                for key in try state.names(in: name) {
                    guard try state.stamp("\(name)/\(key)")?.isDirectory == true else {
                        omit("\(name)/\(key)", .unrecognized)
                        continue
                    }
                    for file in try state.names(in: "\(name)/\(key)") {
                        let path = "\(name)/\(key)/\(file)"
                        if file.hasSuffix(".json") { try addOptional(state, path, to: path) } else { omit(path, .unrecognized) }
                    }
                }
            case "Workflows":
                for file in try state.names(in: name) {
                    let path = "\(name)/\(file)"
                    if file.hasSuffix(".md") { try add(state, path, to: path, .verbatim) } else { omit(path, .unrecognized) }
                }
            case "windowSessions.json": try addOptional(state, name, to: name, .windows)
            default: omit(name, .notTransferred)
            }
        }
    }

    private mutating func addNamed(
        _ known: Set<String>, in directory: String, _ state: MinibrainSourceTree, _ content: MinibrainImportPlan.File.Content
    ) throws {
        for name in try state.names(in: directory) {
            let path = directory + "/" + name
            if known.contains(name) { try addOptional(state, path, to: path, content) } else { omit(path, .notTransferred) }
        }
    }

    /// An optional JSON file. If this version cannot read what it says, it is left behind, and the user
    /// sees that before agreeing. If the file itself is unsafe or unavailable, nothing is imported.
    private mutating func addOptional(
        _ tree: MinibrainSourceTree, _ path: String, to target: String, _ content: MinibrainImportPlan.File.Content = .verbatim
    ) throws {
        guard try tree.exists(path) else { return }
        let data = try tree.read(path)
        guard MinibrainImportRecordTransform.canImport(data, as: content) else { return omit(target, .unsupportedOrDamaged) }
        try add(tree, path, to: target, content)
    }

    private mutating func addDirectory(_ tree: MinibrainSourceTree, _ directory: String, to target: String) throws {
        for name in try tree.names(in: directory) {
            let path = directory + "/" + name
            if try tree.stamp(path)?.isDirectory == true { try addDirectory(tree, path, to: target + "/" + name) }
            else { try add(tree, path, to: target + "/" + name, .attachment) }
        }
    }

    private mutating func add(_ tree: MinibrainSourceTree, _ path: String, to target: String, _ content: MinibrainImportPlan.File.Content) throws {
        guard let stamp = try tree.stamp(path) else { return }
        guard stamp.isRegularFile else { throw MinibrainSourceTree.Failure.unsafe(tree.path(path)) }
        try append(.init(tree: tree, source: path, destination: target, content: content, bytes: stamp.size))
    }

    private mutating func append(_ file: MinibrainImportPlan.File) throws {
        try checkCancellation()
        // The new profile may be on a volume that does not tell such names apart.
        guard destinations.insert(file.destination.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
            throw MinibrainImportFailure.conflicting(file.tree.path(file.source))
        }
        files.append(file)
    }

    private mutating func omit(_ item: String, _ reason: MinibrainImportReport.Omission.Reason) {
        omissions.append(.init(item: item, reason: reason))
    }

    /// The output, the largest database three times over, grouped conversations twice, and headroom.
    private func requiredBytes(_ state: MinibrainSourceTree, oracle: [String], databases: [String]) throws -> Int64 {
        let output = files.reduce(Int64(0)) { $0 + $1.bytes }
        let grouped = try oracle.reduce(Int64(0)) { try $0 + (state.stamp($1)?.size ?? 0) }
        let database = try databases.map { try MinibrainSQLiteSnapshot.requiredScratchBytes(state, database: $0) }.max() ?? 0
        return output + output / 10 + grouped * 2 + database + 64 << 20
    }

    // MARK: - Paths

    /// One reader per folder, so that `verify` covers everything that was looked at.
    private mutating func tree(_ root: URL) -> MinibrainSourceTree {
        let root = root.standardizedFileURL
        if let known = trees[root] { return known }
        let tree = MinibrainSourceTree(root: root, fileFlags: fileFlags, checkCancellation: checkCancellation)
        trees[root] = tree
        return tree
    }

    /// Whether nothing remains to ask the user about. On another disk, or if in doubt, the folder may
    /// only be out of reach. A folder that comes back stops the import unread.
    private mutating func isGone(_ folder: URL) -> Bool {
        Self.volume(of: folder) == nil && (try? tree(folder).exists("")) == false
    }

    /// A source may not contain, or lie in, anything this app writes.
    private mutating func requireSeparate(_ folder: URL) throws {
        // A folder found missing has no links on the way, and is not looked at again.
        let folder = tree(folder).isAbsent ? folder : folder.resolvingSymlinksInPath()
        for own in [destination.applicationSupportRoot, destination.recoveryRoot].map({ $0.resolvingSymlinksInPath() })
            where Self.contains(own, folder) || Self.contains(folder, own)
        {
            throw MinibrainImportFailure.insideDestination(folder.path)
        }
    }
}
