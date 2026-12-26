import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptShared
import RepoPromptWorkspaceContext

struct AgentSkillDefinition: Equatable, Hashable, Identifiable {
    /// Describes where a skill was discovered for prompt labels and stable source buckets.
    ///
    /// Discovery precedence is controlled by `AgentSkillCatalog.SkillRoot.precedenceRank`
    /// so agents can combine namespaces (for example Claude-specific roots plus the
    /// generic `.agents` namespace) without changing source identity raw values.
    enum Source: Int {
        // Claude Code roots
        case workspaceClaudeSkills = 0
        case workspaceClaudeCommands = 1
        case globalClaudeSkills = 2
        case globalClaudeCommands = 3

        // Generic .agents namespace roots
        case workspaceAgentsSkills = 10
        case workspaceAgentsSlash = 11
        case globalAgentsSkills = 12
        case globalAgentsSlash = 13
    }

    let id: String
    let name: String
    let description: String?
    let variant: String?
    let fileURL: URL
    let template: String
    let source: Source
}

extension AgentSkillDefinition {
    /// Creates a display-only `AgentWorkflowDefinition` for showing a skill pill in the chat bubble.
    /// The returned definition has `template: nil` so `wrapUserText` is a no-op — skill expansion
    /// is handled separately by `expandSlashSkillInvocationIfNeeded`.
    func asBubbleWorkflowDefinition() -> AgentWorkflowDefinition {
        AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "/\(name)",
            iconName: "terminal.fill",
            accentColorHex: "#8B5CF6",
            tooltipText: description,
            descriptionText: description,
            template: nil
        )
    }
}

extension AgentSkillDefinition.Source {
    var isGlobal: Bool {
        switch self {
        case .globalClaudeSkills, .globalClaudeCommands, .globalAgentsSkills, .globalAgentsSlash:
            true
        case .workspaceClaudeSkills, .workspaceClaudeCommands, .workspaceAgentsSkills, .workspaceAgentsSlash:
            false
        }
    }

    var promptScopeLabel: String {
        isGlobal ? "global" : "workspace"
    }

    var promptSourceLabel: String {
        switch self {
        case .workspaceClaudeSkills, .globalClaudeSkills:
            ".claude/skills"
        case .workspaceClaudeCommands, .globalClaudeCommands:
            ".claude/commands"
        case .workspaceAgentsSkills, .globalAgentsSkills:
            ".agents/skills"
        case .workspaceAgentsSlash, .globalAgentsSlash:
            ".agents/slash"
        }
    }
}

/// One window's or chat's view of the skills for the folders and provider it last loaded.
/// Catalogs that look up the same folders and provider share one `Entries` entry.
@AgentSessionActor
final class AgentSkillCatalog {
    #if DEBUG
        var test_beforePublish: (@AgentSessionActor () async -> Void)?
        var test_beforeSecondRoot: (@Sendable () async -> Void)?
        var test_scheduledRefreshTask: Task<Void, Never>? {
            refreshTask
        }
    #endif

    // MARK: - Internal types

    /// How files are laid out inside a skill root directory.
    private enum SkillRootFormat {
        /// Subdirectory per skill, each containing a `SKILL.md` definition.
        /// e.g. `.claude/skills/my-skill/SKILL.md`
        case skillFolderSKILLMd
        /// Flat `.md` files in the directory, one per command.
        /// e.g. `.claude/commands/review.md`
        case legacyFlatMd
    }

    /// A single search root together with its source tier, layout format, and discovery precedence.
    private struct SkillRoot {
        let url: URL
        let source: AgentSkillDefinition.Source
        let format: SkillRootFormat
        let precedenceRank: Int
        let rootOrdinal: Int
    }

    private struct ScannedSkillDefinition {
        let definition: AgentSkillDefinition
        let definitionFileKey: String
    }

    private struct DiscoveredSkill {
        let definition: AgentSkillDefinition
        let precedenceRank: Int
        let rootOrdinal: Int
    }

    struct PromptContext {
        let scopeLabel: String
        let sourceLabel: String
        let directoryTree: String?
    }

    private struct DirectoryTreeEntry {
        let url: URL
        let isDirectory: Bool
        let displayName: String
    }

    // MARK: - State

    private nonisolated static let promptTreeMaxDepth = 4
    private nonisolated static let promptTreeMaxChildrenPerDirectory = 12

    private let entries: Entries
    /// Holding the entry keeps it alive for as long as this catalog needs it.
    private var current: Entry?
    private var refreshTask: Task<Void, Never>?
    private var scheduledScan: Scan?

    init(sharing entries: Entries) {
        self.entries = entries
    }

    /// Creates a catalog that shares its entries with no other catalog.
    convenience init(fileManager: FileManager = .default, homeDirectoryURL: URL? = nil) {
        self.init(sharing: Entries(fileManager: fileManager, homeDirectoryURL: homeDirectoryURL))
    }

    // MARK: - Shared entries

    /// Folder order decides which skill wins a shared name, so it is part of the key.
    fileprivate struct EntryKey: Hashable {
        let workspacePaths: [String]
        let agentKind: AgentProviderKind
    }

    @AgentSessionActor
    fileprivate final class Scan {
        let number: UInt64
        let task: Task<[AgentSkillDefinition], Never>
        var waiters = 0

        init(number: UInt64, task: Task<[AgentSkillDefinition], Never>) {
            self.number = number
            self.task = task
        }
    }

    @AgentSessionActor
    fileprivate final class Entry {
        let key: EntryKey
        private(set) var orderedSkills: [AgentSkillDefinition] = []
        private(set) var skillsByName: [String: AgentSkillDefinition] = [:]
        private(set) var runningScan: Scan?
        private var lastStartedScan: UInt64 = 0
        private var publishedScan: UInt64 = 0
        /// Scans numbered below this began before the latest file change.
        private var oldestCurrentScan: UInt64 = 1

        init(key: EntryKey) {
            self.key = key
        }

        var isCurrent: Bool {
            publishedScan >= oldestCurrentScan
        }

        func markDirty() {
            oldestCurrentScan = lastStartedScan + 1
        }

        func scan(joiningRunning: Bool, start: () -> Task<[AgentSkillDefinition], Never>) -> Scan {
            if joiningRunning, let runningScan, !runningScan.task.isCancelled, runningScan.number >= oldestCurrentScan {
                return runningScan
            }
            lastStartedScan += 1
            let scan = Scan(number: lastStartedScan, task: start())
            runningScan = scan
            return scan
        }

        /// Waits for `scan` and publishes it to every holder, unless a newer scan already has been.
        func finish(_ scan: Scan) async {
            scan.waiters += 1
            // Caller cancellation alone must not truncate an otherwise publishable scan.
            let discovered = await scan.task.value
            scan.waiters -= 1
            if runningScan === scan {
                runningScan = nil
            }
            // A cancelled scan may have stopped partway.
            guard !scan.task.isCancelled, scan.number > publishedScan else { return }
            publishedScan = scan.number
            orderedSkills = discovered
            skillsByName = Dictionary(uniqueKeysWithValues: discovered.map { ($0.name.lowercased(), $0) })
        }
    }

    /// The entries in use. References are weak, so an entry goes away with its last catalog.
    @AgentSessionActor
    final class Entries {
        private struct WeakEntry {
            weak var entry: Entry?
        }

        fileprivate let fileManager: FileManager
        fileprivate let homeDirectoryURL: URL
        private var entriesByKey: [EntryKey: WeakEntry] = [:]

        init(fileManager: FileManager = .default, homeDirectoryURL: URL? = nil) {
            self.fileManager = fileManager
            self.homeDirectoryURL = (homeDirectoryURL ?? fileManager.homeDirectoryForCurrentUser).standardizedFileURL
        }

        fileprivate func entry(for key: EntryKey) -> Entry {
            if let entry = entriesByKey[key]?.entry { return entry }
            entriesByKey = entriesByKey.filter { $0.value.entry != nil }
            let entry = Entry(key: key)
            entriesByKey[key] = WeakEntry(entry: entry)
            return entry
        }

        fileprivate func markDirty(folder: String) {
            for (key, value) in entriesByKey where key.workspacePaths.contains(folder) {
                value.entry?.markDirty()
            }
        }

        #if DEBUG
            var test_liveEntryCount: Int {
                entriesByKey.values.count(where: { $0.entry != nil })
            }

            var test_scanWaiterCount: Int {
                entriesByKey.values.reduce(0) { $0 + ($1.entry?.runningScan?.waiters ?? 0) }
            }
        #endif
    }

    // MARK: - Public API

    /// Rescan in the background. Folders this catalog has not loaded yet join a scan already running for them.
    func scheduleRefresh(workspacePaths: [String], agentKind: AgentProviderKind) {
        let key = Self.entryKey(workspacePaths: workspacePaths, agentKind: agentKind)
        refreshTask?.cancel()
        // Stop the superseded scan early, unless another window or chat is waiting for it too.
        if let scheduledScan, scheduledScan.waiters == 1 {
            scheduledScan.task.cancel()
        }
        scheduledScan = nil
        refreshTask = Task { @AgentSessionActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await load(key, joiningRunningScan: current?.key != key, isScheduled: true) { !Task.isCancelled }
            if !Task.isCancelled {
                refreshTask = nil
            }
        }
    }

    /// Perform a full skill rescan. This catalog switches to the result only if `shouldPublish()` allows it.
    func refresh(
        workspacePaths: [String],
        agentKind: AgentProviderKind,
        shouldPublishAsync: (@AgentSessionActor () async -> Bool)? = nil,
        shouldPublish: @AgentSessionActor () -> Bool = { true }
    ) async {
        let key = Self.entryKey(workspacePaths: workspacePaths, agentKind: agentKind)
        await load(
            key,
            joiningRunningScan: false,
            shouldPublishAsync: shouldPublishAsync,
            shouldPublish: shouldPublish
        )
    }

    /// Mark skills dirty so the next `refreshIfNeeded` call triggers a re-scan.
    /// `folder` marks every shared entry that includes it; without one, only this catalog's entry.
    func markDirty(folder: String? = nil, reason: String? = nil) {
        if let folder {
            if let path = Self.canonicalWorkspacePath(folder) {
                entries.markDirty(folder: path)
            }
        } else {
            current?.markDirty()
        }
        #if DEBUG
            if let reason {
                print("[AgentSkillCatalog] marked dirty: \(reason)")
            }
        #endif
    }

    /// Loads skills unless this catalog already holds a current entry for them. A finished scan
    /// is not enough on a first lookup: global folders and projects without a window are not
    /// watched, so another holder's result may be outdated.
    func refreshIfNeeded(
        workspacePaths: [String],
        agentKind: AgentProviderKind,
        shouldPublishAsync: (@AgentSessionActor () async -> Bool)? = nil,
        shouldPublish: @AgentSessionActor () -> Bool = { true }
    ) async {
        let key = Self.entryKey(workspacePaths: workspacePaths, agentKind: agentKind)
        if let current, current.key == key, current.isCurrent {
            return
        }
        await load(
            key,
            joiningRunningScan: true,
            shouldPublishAsync: shouldPublishAsync,
            shouldPublish: shouldPublish
        )
    }

    private func load(
        _ key: EntryKey,
        joiningRunningScan: Bool,
        isScheduled: Bool = false,
        shouldPublishAsync: (@AgentSessionActor () async -> Bool)? = nil,
        shouldPublish: @AgentSessionActor () -> Bool
    ) async {
        let entry = entries.entry(for: key)
        let scan = entry.scan(joiningRunning: joiningRunningScan) { startDiscovery(key) }
        if isScheduled {
            scheduledScan = scan
        }
        await entry.finish(scan)
        if scheduledScan === scan {
            scheduledScan = nil
        }

        #if DEBUG
            await test_beforePublish?()
        #endif
        if let shouldPublishAsync, !(await shouldPublishAsync()) {
            return
        }
        // Check after the last suspension.
        guard shouldPublish() else { return }
        current = entry
    }

    func resolve(name: String) -> AgentSkillDefinition? {
        current?.skillsByName[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    func contains(name: String) -> Bool {
        resolve(name: name) != nil
    }

    func suggestions(prefix: String, limit: Int) -> [AgentSkillDefinition] {
        guard limit > 0, let orderedSkills = current?.orderedSkills else { return [] }
        let trimmedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPrefix = trimmedPrefix.lowercased()

        if normalizedPrefix.isEmpty {
            return Array(orderedSkills.prefix(limit))
        }

        let ranked = orderedSkills.compactMap { skill -> (score: Int, skill: AgentSkillDefinition)? in
            let name = skill.name.lowercased()
            if name == normalizedPrefix {
                return (0, skill)
            }
            if name.hasPrefix(normalizedPrefix) {
                return (1, skill)
            }
            if name.contains(normalizedPrefix) {
                return (2, skill)
            }
            if let description = skill.description?.lowercased(), description.contains(normalizedPrefix) {
                return (3, skill)
            }
            return nil
        }

        return ranked
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score < rhs.score
                }
                return lhs.skill.name.localizedCaseInsensitiveCompare(rhs.skill.name) == .orderedAscending
            }
            .map(\.skill)
            .prefix(limit)
            .map(\.self)
    }

    func promptContext(for definition: AgentSkillDefinition) -> PromptContext {
        PromptContext(
            scopeLabel: definition.source.promptScopeLabel,
            sourceLabel: definition.source.promptSourceLabel,
            directoryTree: Self.renderPromptDirectoryTree(
                for: definition,
                fileManager: entries.fileManager,
                homeDirectoryURL: entries.homeDirectoryURL
            )
        )
    }

    // MARK: - Discovery internals

    private static func entryKey(workspacePaths: [String], agentKind: AgentProviderKind) -> EntryKey {
        EntryKey(workspacePaths: workspacePaths.compactMap { canonicalWorkspacePath($0) }, agentKind: agentKind)
    }

    private nonisolated static func canonicalWorkspacePath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private func startDiscovery(_ key: EntryKey) -> Task<[AgentSkillDefinition], Never> {
        let roots = skillSearchRoots(workspacePaths: key.workspacePaths, agentKind: key.agentKind)
        let fileManager = entries.fileManager
        #if DEBUG
            let beforeSecondRoot = test_beforeSecondRoot
        #endif
        return Task.detached(priority: .utility) {
            var winnersByName: [String: DiscoveredSkill] = [:]
            var seenRootKeys = Set<String>()
            var seenDefinitionFileKeys = Set<String>()

            let orderedRoots = roots.sorted { lhs, rhs in
                if lhs.precedenceRank != rhs.precedenceRank {
                    return lhs.precedenceRank < rhs.precedenceRank
                }
                return lhs.rootOrdinal < rhs.rootOrdinal
            }

            #if DEBUG
                var traversalIndex = 0
            #endif
            for root in orderedRoots {
                #if DEBUG
                    if traversalIndex == 1 { await beforeSecondRoot?() }
                    traversalIndex += 1
                #endif
                if Task.isCancelled { break }
                guard let rootDirectoryKey = Self.canonicalExistingDirectoryKey(for: root.url, fileManager: fileManager) else {
                    continue
                }
                let rootDedupKey = "\(rootDirectoryKey)|\(root.format)"
                guard seenRootKeys.insert(rootDedupKey).inserted else {
                    continue
                }

                for scanned in Self.scanSkillDefinitions(
                    in: root.url,
                    source: root.source,
                    format: root.format,
                    rootDirectoryKey: rootDirectoryKey,
                    fileManager: fileManager
                ) {
                    if Task.isCancelled { break }
                    guard seenDefinitionFileKeys.insert(scanned.definitionFileKey).inserted else {
                        continue
                    }
                    let key = scanned.definition.name.lowercased()
                    if winnersByName[key] == nil {
                        winnersByName[key] = DiscoveredSkill(
                            definition: scanned.definition,
                            precedenceRank: root.precedenceRank,
                            rootOrdinal: root.rootOrdinal
                        )
                    }
                }
            }

            return winnersByName.values
                .sorted { lhs, rhs in
                    if lhs.precedenceRank != rhs.precedenceRank {
                        return lhs.precedenceRank < rhs.precedenceRank
                    }
                    let nameComparison = lhs.definition.name.localizedCaseInsensitiveCompare(rhs.definition.name)
                    if nameComparison != .orderedSame {
                        return nameComparison == .orderedAscending
                    }
                    return lhs.rootOrdinal < rhs.rootOrdinal
                }
                .map(\.definition)
        }
    }

    /// Returns agent-specific search roots in precedence order.
    ///
    /// Scans **all** workspace paths (loaded roots) for workspace-scoped skills,
    /// then appends global roots. First definition per name wins — earlier roots
    /// take precedence over later ones, and workspace scope generally beats global.
    private func skillSearchRoots(workspacePaths: [String], agentKind: AgentProviderKind) -> [SkillRoot] {
        var roots: [SkillRoot] = []
        let globalRoots = AgentSupportDirectoryCatalog.globalRootURLs(homeDirectoryURL: entries.homeDirectoryURL)

        func appendWorkspaceRoots(
            relativeRoot: String,
            source: AgentSkillDefinition.Source,
            format: SkillRootFormat,
            precedenceRank: Int
        ) {
            for (ordinal, workspacePath) in workspacePaths.enumerated() {
                let workspaceURL = URL(fileURLWithPath: workspacePath)
                roots.append(SkillRoot(
                    url: workspaceURL.appendingPathComponent(relativeRoot, isDirectory: true),
                    source: source,
                    format: format,
                    precedenceRank: precedenceRank,
                    rootOrdinal: ordinal
                ))
            }
        }

        func appendGlobalRoot(
            url: URL,
            source: AgentSkillDefinition.Source,
            format: SkillRootFormat,
            precedenceRank: Int
        ) {
            roots.append(SkillRoot(
                url: url,
                source: source,
                format: format,
                precedenceRank: precedenceRank,
                rootOrdinal: 0
            ))
        }

        switch agentKind {
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            appendWorkspaceRoots(
                relativeRoot: ".claude/skills",
                source: .workspaceClaudeSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 0
            )
            appendWorkspaceRoots(
                relativeRoot: ".claude/commands",
                source: .workspaceClaudeCommands,
                format: .legacyFlatMd,
                precedenceRank: 1
            )
            appendWorkspaceRoots(
                relativeRoot: ".agents/skills",
                source: .workspaceAgentsSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 2
            )
            appendWorkspaceRoots(
                relativeRoot: ".agents/slash",
                source: .workspaceAgentsSlash,
                format: .legacyFlatMd,
                precedenceRank: 3
            )
            appendGlobalRoot(
                url: globalRoots.claudeSkills,
                source: .globalClaudeSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 4
            )
            appendGlobalRoot(
                url: globalRoots.claudeCommands,
                source: .globalClaudeCommands,
                format: .legacyFlatMd,
                precedenceRank: 5
            )
            appendGlobalRoot(
                url: globalRoots.agentsSkills,
                source: .globalAgentsSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 6
            )
            appendGlobalRoot(
                url: globalRoots.agentsSlash,
                source: .globalAgentsSlash,
                format: .legacyFlatMd,
                precedenceRank: 7
            )

        case .codexExec, .openCode, .cursor, .grokBuild, .antigravity, .devin:
            // Codex, OpenCode, and Cursor continue to share only the generic `.agents` namespace.
            appendWorkspaceRoots(
                relativeRoot: ".agents/skills",
                source: .workspaceAgentsSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 0
            )
            appendWorkspaceRoots(
                relativeRoot: ".agents/slash",
                source: .workspaceAgentsSlash,
                format: .legacyFlatMd,
                precedenceRank: 1
            )
            appendGlobalRoot(
                url: globalRoots.agentsSkills,
                source: .globalAgentsSkills,
                format: .skillFolderSKILLMd,
                precedenceRank: 2
            )
            appendGlobalRoot(
                url: globalRoots.agentsSlash,
                source: .globalAgentsSlash,
                format: .legacyFlatMd,
                precedenceRank: 3
            )
        }

        return roots
    }

    // MARK: - Scanning

    /// Scan a single root for skill definitions, dispatching on the root's format.
    private nonisolated static func scanSkillDefinitions(
        in directory: URL,
        source: AgentSkillDefinition.Source,
        format: SkillRootFormat,
        rootDirectoryKey: String,
        fileManager: FileManager
    ) -> [ScannedSkillDefinition] {
        switch format {
        case .skillFolderSKILLMd:
            scanSkillFolderDefinitions(
                in: directory,
                source: source,
                rootDirectoryKey: rootDirectoryKey,
                fileManager: fileManager
            )
        case .legacyFlatMd:
            scanLegacyFlatDefinitions(in: directory, source: source, fileManager: fileManager)
        }
    }

    /// Scan for `SKILL.md` files inside per-skill subdirectories (e.g. `.claude/skills/deploy/SKILL.md`).
    private nonisolated static func scanSkillFolderDefinitions(
        in directory: URL,
        source: AgentSkillDefinition.Source,
        rootDirectoryKey: String,
        fileManager: FileManager
    ) -> [ScannedSkillDefinition] {
        var visitedDirectoryKeys: Set<String> = [rootDirectoryKey]
        var definitions: [ScannedSkillDefinition] = []

        func walk(_ directoryURL: URL) {
            if Task.isCancelled { return }
            let contents = (try? fileManager.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants]
            )) ?? canonicalExistingDirectoryKey(for: directoryURL, fileManager: fileManager).flatMap { resolvedDirectoryKey in
                try? fileManager.contentsOfDirectory(
                    at: URL(fileURLWithPath: resolvedDirectoryKey, isDirectory: true),
                    includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey],
                    options: [.skipsPackageDescendants]
                )
            }
            guard let contents else { return }

            let sortedContents = contents.sorted {
                $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
            }
            for rawEntryURL in sortedContents {
                if Task.isCancelled { return }
                // Preserve the user-visible traversal path even when `directoryURL` is a symlink
                // and Foundation reports children using the resolved target path.
                let entryURL = directoryURL.appendingPathComponent(rawEntryURL.lastPathComponent)
                if entryURL.lastPathComponent.caseInsensitiveCompare("SKILL.md") == .orderedSame {
                    guard let fileKey = canonicalExistingFileKey(for: entryURL, fileManager: fileManager),
                          let definition = parseSkillDefinition(from: entryURL, source: source, fallbackName: entryURL.deletingLastPathComponent().lastPathComponent)
                    else { continue }
                    definitions.append(ScannedSkillDefinition(definition: definition, definitionFileKey: fileKey))
                    continue
                }

                let values = try? entryURL.resourceValues(forKeys: [.isPackageKey])
                if values?.isPackage == true {
                    continue
                }
                guard let directoryKey = canonicalExistingDirectoryKey(for: entryURL, fileManager: fileManager),
                      visitedDirectoryKeys.insert(directoryKey).inserted
                else {
                    continue
                }
                walk(entryURL)
            }
        }

        walk(directory)
        return definitions
    }

    /// Scan for flat `.md` files directly inside a legacy command/slash directory.
    /// Non-recursive — only immediate children are considered to avoid picking up
    /// unrelated documentation nested deeper in the tree.
    private nonisolated static func scanLegacyFlatDefinitions(
        in directory: URL,
        source: AgentSkillDefinition.Source,
        fileManager: FileManager
    ) -> [ScannedSkillDefinition] {
        let contents = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )) ?? canonicalExistingDirectoryKey(for: directory, fileManager: fileManager).flatMap { resolvedDirectoryKey in
            try? fileManager.contentsOfDirectory(
                at: URL(fileURLWithPath: resolvedDirectoryKey, isDirectory: true),
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        }
        guard let contents else { return [] }

        var definitions: [ScannedSkillDefinition] = []
        let sortedContents = contents.sorted {
            $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending
        }
        for rawFileURL in sortedContents {
            if Task.isCancelled { break }
            let fileURL = directory.appendingPathComponent(rawFileURL.lastPathComponent)
            // Only accept .md files
            guard fileURL.pathExtension.caseInsensitiveCompare("md") == .orderedSame else { continue }
            // Skip SKILL.md files (those belong to the folder-based format)
            guard fileURL.lastPathComponent.caseInsensitiveCompare("SKILL.md") != .orderedSame else { continue }
            guard let fileKey = canonicalExistingFileKey(for: fileURL, fileManager: fileManager),
                  let definition = parseSkillDefinition(from: fileURL, source: source, fallbackName: fileURL.deletingPathExtension().lastPathComponent)
            else { continue }
            definitions.append(ScannedSkillDefinition(definition: definition, definitionFileKey: fileKey))
        }
        return definitions
    }

    private nonisolated static func canonicalExistingDirectoryKey(
        for url: URL,
        fileManager: FileManager
    ) -> String? {
        existingPathKey(for: url, expectedDirectory: true, fileManager: fileManager)
    }

    private nonisolated static func canonicalExistingFileKey(
        for url: URL,
        fileManager: FileManager
    ) -> String? {
        existingPathKey(for: url, expectedDirectory: false, fileManager: fileManager)
    }

    private nonisolated static func existingPathKey(
        for url: URL,
        expectedDirectory: Bool,
        fileManager: FileManager
    ) -> String? {
        let normalizedPath = AgentSupportDirectoryCatalog.normalizedPath(for: url.path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: normalizedPath, isDirectory: &isDirectory) else {
            return nil
        }

        let resolvedPath = AgentSupportDirectoryCatalog.normalizedPath(
            for: URL(fileURLWithPath: normalizedPath)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
        )
        if isDirectory.boolValue == expectedDirectory {
            return resolvedPath
        }

        var resolvedIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: resolvedPath, isDirectory: &resolvedIsDirectory),
              resolvedIsDirectory.boolValue == expectedDirectory
        else {
            return nil
        }
        return resolvedPath
    }

    // MARK: - Parsing

    /// Folder skills use the parent directory; legacy flat commands use the filename stem.
    private nonisolated static func parseSkillDefinition(from fileURL: URL, source: AgentSkillDefinition.Source, fallbackName: String) -> AgentSkillDefinition? {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return nil
        }
        let frontmatter = parseFrontmatter(from: content)
        return buildDefinition(content: content, frontmatter: frontmatter, fallbackName: fallbackName, fileURL: fileURL, source: source)
    }

    /// Shared builder that constructs an `AgentSkillDefinition` from parsed content and metadata.
    private nonisolated static func buildDefinition(
        content: String,
        frontmatter: [String: String],
        fallbackName: String,
        fileURL: URL,
        source: AgentSkillDefinition.Source
    ) -> AgentSkillDefinition? {
        let rawName = (frontmatter["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? fallbackName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else {
            return nil
        }
        let commandName = rawName.hasPrefix("/") ? String(rawName.dropFirst()) : rawName
        guard !commandName.isEmpty else {
            return nil
        }

        let description = frontmatter["description"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let variant = frontmatter["\(MCPFilesystemIdentity.current.managedSkillKeyPrefix)variant"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stableID = "\(source.rawValue):\(commandName.lowercased()):\(fileURL.path)"
        return AgentSkillDefinition(
            id: stableID,
            name: commandName,
            description: description?.isEmpty == true ? nil : description,
            variant: variant?.isEmpty == true ? nil : variant,
            fileURL: fileURL,
            template: content,
            source: source
        )
    }

    private nonisolated static func parseFrontmatter(from content: String) -> [String: String] {
        let lines = content.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) == "---" else {
            return [:]
        }

        var values: [String: String] = [:]
        var foundClosingMarker = false
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == "---" {
                foundClosingMarker = true
                break
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("#"),
                  let colonIndex = trimmed.firstIndex(of: ":")
            else {
                continue
            }

            let key = String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            var value = String(trimmed[trimmed.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            } else if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            values[key] = value
        }
        guard foundClosingMarker else {
            return [:]
        }
        return values
    }

    private nonisolated static func renderPromptDirectoryTree(
        for definition: AgentSkillDefinition,
        fileManager: FileManager,
        homeDirectoryURL: URL
    ) -> String? {
        if definition.fileURL.lastPathComponent.caseInsensitiveCompare("SKILL.md") == .orderedSame {
            let rootURL = definition.fileURL.deletingLastPathComponent()
            return renderFolderTree(
                rootURL: rootURL,
                fileManager: fileManager,
                homeDirectoryURL: homeDirectoryURL,
                fallbackLeafName: definition.fileURL.lastPathComponent
            )
        }

        let parentURL = definition.fileURL.deletingLastPathComponent()
        let rootLabel = displayPath(parentURL, homeDirectoryURL: homeDirectoryURL)
        return "\(rootLabel)\n└── \(definition.fileURL.lastPathComponent)"
    }

    private nonisolated static func renderFolderTree(
        rootURL: URL,
        fileManager: FileManager,
        homeDirectoryURL: URL,
        fallbackLeafName: String
    ) -> String {
        var lines = [displayPath(rootURL, homeDirectoryURL: homeDirectoryURL)]
        let appendedChildren = appendDirectoryTree(
            at: rootURL,
            prefix: "",
            depth: 0,
            lines: &lines,
            fileManager: fileManager
        )
        if !appendedChildren {
            lines.append("└── \(fallbackLeafName)")
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    private nonisolated static func appendDirectoryTree(
        at directoryURL: URL,
        prefix: String,
        depth: Int,
        lines: inout [String],
        fileManager: FileManager
    ) -> Bool {
        guard let entries = directoryEntries(at: directoryURL, fileManager: fileManager), !entries.isEmpty else {
            return false
        }

        if depth >= promptTreeMaxDepth {
            lines.append(prefix + "└── ...")
            return true
        }

        let visibleEntries = Array(entries.prefix(promptTreeMaxChildrenPerDirectory))
        let hasOverflow = entries.count > visibleEntries.count

        for (index, entry) in visibleEntries.enumerated() {
            let isLastVisibleEntry = index == visibleEntries.count - 1 && !hasOverflow
            let branch = isLastVisibleEntry ? "└── " : "├── "
            lines.append(prefix + branch + entry.displayName)
            if entry.isDirectory {
                let childPrefix = prefix + (isLastVisibleEntry ? "    " : "│   ")
                _ = appendDirectoryTree(
                    at: entry.url,
                    prefix: childPrefix,
                    depth: depth + 1,
                    lines: &lines,
                    fileManager: fileManager
                )
            }
        }

        if hasOverflow {
            lines.append(prefix + "└── ...")
        }

        return true
    }

    private nonisolated static func directoryEntries(
        at directoryURL: URL,
        fileManager: FileManager
    ) -> [DirectoryTreeEntry]? {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return nil
        }

        return contents
            .map { entryURL in
                let values = try? entryURL.resourceValues(forKeys: [.isDirectoryKey])
                let isDirectory = values?.isDirectory == true
                return DirectoryTreeEntry(
                    url: entryURL,
                    isDirectory: isDirectory,
                    displayName: entryURL.lastPathComponent + (isDirectory ? "/" : "")
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    private nonisolated static func displayPath(_ url: URL, homeDirectoryURL: URL) -> String {
        let standardizedPath = url.standardizedFileURL.path
        let homePath = homeDirectoryURL.standardizedFileURL.path
        if standardizedPath == homePath {
            return "~"
        }
        let homePrefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        if standardizedPath.hasPrefix(homePrefix) {
            return "~/" + String(standardizedPath.dropFirst(homePrefix.count))
        }
        return standardizedPath
    }
}
