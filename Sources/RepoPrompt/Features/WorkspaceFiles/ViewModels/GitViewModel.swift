import Combine
import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptSettingsCore
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
final class GitViewModel: ObservableObject {
    @Published var selectedRootFolder: WorkspaceRootRecord?
    @Published var unstagedFiles: [VCSUncommittedFile] = []
    @Published var availableRootFolders: [WorkspaceRootRecord] = []
    @Published private var gitEnabledStatus: [String: Bool] = [:] // fullPath -> isGitRepo
    @Published private(set) var gitWorktreeContextsByRootPath: [String: GitWorktreeContextSummary] = [:]

    var gitWorktreeContextChanges: AnyPublisher<Void, Never> {
        $gitWorktreeContextsByRootPath
            .map { _ in () }
            .receive(on: RunLoop.main)
            .eraseToAnyPublisher()
    }

    func gitWorktreeContext(forStandardizedRootPath path: String) -> GitWorktreeContextSummary? {
        let key = CheckoutPathIdentity.canonicalPathOrOriginal(path)
        return gitWorktreeContextsByRootPath[key] ?? gitWorktreeContextsByRootPath[path]
    }

    private func setGitWorktreeContextsByRootPath(_ contexts: [String: GitWorktreeContextSummary]) {
        guard gitWorktreeContextsByRootPath != contexts else { return }
        gitWorktreeContextsByRootPath = contexts
    }

    private func setGitWorktreeContext(_ context: GitWorktreeContextSummary?, forStandardizedRootPath path: String) {
        let key = CheckoutPathIdentity.canonicalPathOrOriginal(path)
        if let context {
            guard gitWorktreeContextsByRootPath[key] != context else { return }
            var next = gitWorktreeContextsByRootPath
            next[key] = context
            gitWorktreeContextsByRootPath = next
        } else {
            guard gitWorktreeContextsByRootPath[key] != nil else { return }
            var next = gitWorktreeContextsByRootPath
            next.removeValue(forKey: key)
            gitWorktreeContextsByRootPath = next
        }
    }

    @Published var selectedDiffBranch: String = "HEAD"

    // Persistent setting for git diff inclusion mode
    @Published var gitDiffInclusionMode: GitDiffInclusionMode = .none
    @AppStorage("gitDiffInclusionMode") private var gitDiffInclusionModeStorage: String = GitDiffInclusionMode.none.rawValue

    // Background actor for git operations
    private let statusActor: GitStatusActor
    private var statusStreamTask: Task<Void, Never>?

    private var cancellables = Set<AnyCancellable>()
    private weak var fileManager: WorkspaceFilesViewModel?
    private var rootUpdateTask: Task<Void, Never>?
    private var rootUpdateGeneration: Int = 0
    private var lastVisibleRootPaths: [String] = []
    private var lastVisibleRootRawPaths: [String] = []
    private var gitContextRefreshTask: Task<Void, Never>?
    private let gitContextRefreshIntervalNanoseconds: UInt64
    private var gitContextRefreshDelayNanoseconds: UInt64
    private var gitContextRefreshActivityGeneration: UInt64 = 0
    private let refreshGitContexts: @Sendable ([String]) async -> [GitStatusActor.RepoDetection]
    private var isRefreshingGitContexts = false
    private var isPreparingForWindowClose = false
    private var pendingWindowCloseTasks: [Task<Void, Never>] = []

    private var currentGitRootPath: String?

    init(
        fileManager: WorkspaceFilesViewModel? = nil,
        statusActor: GitStatusActor = GitStatusActor(),
        gitContextRefreshIntervalNanoseconds: UInt64 = 2_500_000_000,
        refreshGitContexts: (@Sendable ([String]) async -> [GitStatusActor.RepoDetection])? = nil
    ) {
        self.fileManager = fileManager
        self.statusActor = statusActor
        self.gitContextRefreshIntervalNanoseconds = gitContextRefreshIntervalNanoseconds
        gitContextRefreshDelayNanoseconds = gitContextRefreshIntervalNanoseconds
        self.refreshGitContexts = refreshGitContexts ?? { roots in
            await statusActor.updateRoots(roots)
        }

        // Initialize @Published from @AppStorage
        gitDiffInclusionMode = GitDiffInclusionMode(rawValue: gitDiffInclusionModeStorage) ?? .none

        setupActorSubscription()
        setupModeObservers()
    }

    private func setupActorSubscription() {
        statusStreamTask = Task { [weak self, statusActor] in
            for await snapshot in statusActor.statusStream {
                guard let self else { break }
                apply(snapshot)
            }
        }
    }

    private func apply(_ snapshot: GitStatusActor.GitStatusSnapshot) {
        // Only apply if this snapshot matches the current selected root
        // (or if we have no selection yet)
        if let selected = selectedRootFolder, !snapshot.rootPath.isEmpty {
            guard selected.fullPath == snapshot.rootPath else { return }
        }

        unstagedFiles = snapshot.unstagedFiles
        currentGitRootPath = snapshot.gitRootPath
        if !snapshot.rootPath.isEmpty {
            let contextKey = if selectedRootFolder?.fullPath == snapshot.rootPath {
                selectedRootFolder?.standardizedFullPath ?? snapshot.rootPath
            } else {
                snapshot.rootPath
            }
            setGitWorktreeContext(snapshot.gitWorktreeContext, forStandardizedRootPath: contextKey)
        }
        reconcileSelectedDiffBranchIfInvalid(against: snapshot)
    }

    private func setupModeObservers() {
        // Sync @Published to @AppStorage and delegate mode changes to actor
        $gitDiffInclusionMode
            .dropFirst()
            .sink { [weak self] newValue in
                guard let self else { return }
                gitDiffInclusionModeStorage = newValue.rawValue

                // Don't clear UI state when switching to .none - changes should remain visible
                // Only the diff inclusion in prompts is affected by the mode

                Task { [statusActor = self.statusActor] in
                    await statusActor.setInclusionMode(newValue)
                }
            }
            .store(in: &cancellables)

        // React to changes in selected root folder
        $selectedRootFolder
            .dropFirst()
            .sink { [weak self] newFolder in
                guard let self else { return }
                Task { [statusActor = self.statusActor] in
                    await statusActor.setSelectedRoot(newFolder?.fullPath)
                }
            }
            .store(in: &cancellables)

        // React to changes in comparison branch
        $selectedDiffBranch
            .dropFirst()
            .sink { [weak self] newBranch in
                guard let self else { return }
                Task { [statusActor = self.statusActor] in
                    await statusActor.setSelectedDiffBranch(newBranch)
                }
            }
            .store(in: &cancellables)
    }

    func updateRootFolders(_ rootFolders: [WorkspaceRootRecord]) {
        guard !isPreparingForWindowClose else { return }
        availableRootFolders = rootFolders

        gitEnabledStatus = gitEnabledStatus.filter { key, _ in
            rootFolders.contains { $0.fullPath == key }
        }
        let visibleStandardizedPaths = Set(rootFolders.map { CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath) })
        setGitWorktreeContextsByRootPath(gitWorktreeContextsByRootPath.filter { key, _ in
            visibleStandardizedPaths.contains(key)
        })

        let rootPaths = rootFolders.map(\.fullPath)
        let standardizedRootPaths = rootFolders.map { CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath) }
        let standardizedPathByRootPath = Self.standardizedPathByRootPath(for: rootFolders)
        if lastVisibleRootRawPaths != rootPaths || lastVisibleRootPaths != standardizedRootPaths {
            resetGitContextRefreshBackoff()
        }
        lastVisibleRootPaths = standardizedRootPaths
        lastVisibleRootRawPaths = rootPaths
        updateGitContextRefreshLoop()
        rootUpdateGeneration &+= 1
        let generation = rootUpdateGeneration
        let inclusionMode = gitDiffInclusionMode

        rootUpdateTask?.cancel()
        rootUpdateTask = Task { [weak self, statusActor, rootFolders, rootPaths, standardizedRootPaths, standardizedPathByRootPath, generation, inclusionMode] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            let currentInclusionMode = await MainActor.run {
                self?.gitDiffInclusionMode ?? inclusionMode
            }

            // Ensure the actor has the current inclusion policy before a selected-root change can refresh.
            await statusActor.setInclusionMode(currentInclusionMode)
            let detections = await statusActor.updateRoots(rootPaths)
            guard !Task.isCancelled else { return }

            let updateResult = await MainActor.run { [weak self] () -> (isCurrent: Bool, selectedRootPath: String?) in
                guard let self else { return (false, nil) }
                guard generation == rootUpdateGeneration else { return (false, nil) }
                guard standardizedRootPaths == lastVisibleRootPaths else { return (false, nil) }

                applyRootDetections(detections, standardizedPathByRootPath: standardizedPathByRootPath)

                let gitFolders = gitEnabledRootFolders
                if selectedRootFolder == nil ||
                    !gitFolders.contains(where: { $0.id == self.selectedRootFolder?.id })
                {
                    selectedRootFolder = gitFolders.first ?? rootFolders.first
                }
                return (true, selectedRootFolder?.fullPath)
            }
            guard updateResult.isCurrent else { return }
            await statusActor.setSelectedRoot(updateResult.selectedRootPath)
        }
    }

    private static func standardizedPathByRootPath(for rootFolders: [WorkspaceRootRecord]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: rootFolders.map {
            ($0.fullPath, CheckoutPathIdentity.canonicalPathOrOriginal($0.standardizedFullPath))
        })
    }

    @discardableResult
    private func applyRootDetections(
        _ detections: [GitStatusActor.RepoDetection],
        standardizedPathByRootPath: [String: String]
    ) -> Bool {
        var map: [String: Bool] = [:]
        var contexts: [String: GitWorktreeContextSummary] = [:]
        for detection in detections {
            map[detection.rootPath] = detection.isGitRepo
            if let context = detection.gitWorktreeContext {
                let standardizedPath = standardizedPathByRootPath[detection.rootPath]
                    ?? CheckoutPathIdentity.canonicalPathOrOriginal(detection.rootPath)
                contexts[standardizedPath] = context
            }
        }
        let changed = gitEnabledStatus != map || gitWorktreeContextsByRootPath != contexts
        if gitEnabledStatus != map {
            gitEnabledStatus = map
        }
        setGitWorktreeContextsByRootPath(contexts)
        return changed
    }

    private func resetGitContextRefreshBackoff() {
        gitContextRefreshActivityGeneration &+= 1
        gitContextRefreshDelayNanoseconds = gitContextRefreshIntervalNanoseconds
    }

    private func updateGitContextRefreshLoop() {
        guard !isPreparingForWindowClose else { return }
        guard !lastVisibleRootRawPaths.isEmpty else {
            gitContextRefreshTask?.cancel()
            gitContextRefreshTask = nil
            return
        }
        guard gitContextRefreshTask == nil else { return }
        let refreshGitContexts = refreshGitContexts
        gitContextRefreshTask = Task { [weak self, refreshGitContexts] in
            while !Task.isCancelled {
                guard let intervalNanoseconds = self?.gitContextRefreshDelayNanoseconds else { break }
                if intervalNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: intervalNanoseconds)
                }
                guard !Task.isCancelled else { break }
                guard let request = self?.beginPeriodicGitContextRefresh() else {
                    if self == nil {
                        break
                    }
                    continue
                }
                let detections = await refreshGitContexts(request.rootPaths)
                let shouldApply = !Task.isCancelled
                self?.finishPeriodicGitContextRefresh(
                    request,
                    detections: detections,
                    shouldApply: shouldApply
                )
            }
        }
    }

    func prepareForWindowClose() {
        guard !isPreparingForWindowClose else { return }
        isPreparingForWindowClose = true

        let tasks = [
            statusStreamTask,
            rootUpdateTask,
            gitContextRefreshTask
        ].compactMap(\.self)
        tasks.forEach { $0.cancel() }
        pendingWindowCloseTasks = tasks

        statusStreamTask = nil
        rootUpdateTask = nil
        gitContextRefreshTask = nil
    }

    func shutdownForWindowClose() async {
        prepareForWindowClose()
        await statusActor.shutdown()
        let tasks = pendingWindowCloseTasks
        for task in tasks {
            await task.value
        }
        pendingWindowCloseTasks.removeAll()
        await statusActor.invalidateUntrackedStats()
    }

    #if DEBUG
        var test_gitContextRefreshDelayNanoseconds: UInt64 {
            gitContextRefreshDelayNanoseconds
        }

        func test_beginPeriodicGitContextRefresh() -> (([GitStatusActor.RepoDetection], Bool) -> Void)? {
            guard let request = beginPeriodicGitContextRefresh() else { return nil }
            return { [weak self] detections, shouldApply in
                self?.finishPeriodicGitContextRefresh(request, detections: detections, shouldApply: shouldApply)
            }
        }

        var test_hasGitContextRefreshTask: Bool {
            gitContextRefreshTask != nil
        }

        var test_pendingWindowCloseTaskCount: Int {
            pendingWindowCloseTasks.count
        }
    #endif

    private struct PeriodicGitContextRefreshRequest {
        let activityGeneration: UInt64
        let rootPaths: [String]
        let standardizedRootPaths: [String]
        let standardizedPathByRootPath: [String: String]
    }

    private func beginPeriodicGitContextRefresh() -> PeriodicGitContextRefreshRequest? {
        guard !isRefreshingGitContexts else { return nil }
        let rootPaths = lastVisibleRootRawPaths
        guard !rootPaths.isEmpty else { return nil }
        isRefreshingGitContexts = true
        return PeriodicGitContextRefreshRequest(
            activityGeneration: gitContextRefreshActivityGeneration,
            rootPaths: rootPaths,
            standardizedRootPaths: lastVisibleRootPaths,
            standardizedPathByRootPath: Self.standardizedPathByRootPath(for: availableRootFolders)
        )
    }

    private func finishPeriodicGitContextRefresh(
        _ request: PeriodicGitContextRefreshRequest,
        detections: [GitStatusActor.RepoDetection],
        shouldApply: Bool
    ) {
        isRefreshingGitContexts = false
        guard shouldApply,
              request.rootPaths == lastVisibleRootRawPaths,
              request.standardizedRootPaths == lastVisibleRootPaths
        else { return }
        let changed = applyRootDetections(
            detections,
            standardizedPathByRootPath: request.standardizedPathByRootPath
        )
        // Activity during a suspended refresh must not be undone by its old completion.
        guard request.activityGeneration == gitContextRefreshActivityGeneration else { return }
        if changed {
            resetGitContextRefreshBackoff()
        } else {
            // Keep external worktree discovery bounded while suppressing idle Git processes.
            // Never shorten an explicitly injected base interval, or overflow the delay.
            let maximum = max(gitContextRefreshIntervalNanoseconds, 30_000_000_000)
            let doubled = gitContextRefreshDelayNanoseconds.multipliedReportingOverflow(by: 2)
            gitContextRefreshDelayNanoseconds = doubled.overflow ? maximum : min(doubled.partialValue, maximum)
        }
    }

    func loadGitBranchSwitchOptions(forRootPath rootPath: String) async throws -> GitBranchSwitchOptions {
        try await statusActor.loadGitBranchSwitchOptions(forRootPath: rootPath)
    }

    func preflightGitBranchSwitch(
        branchName: String,
        forRootPath rootPath: String
    ) async throws -> GitBranchSwitchPreflight {
        try await statusActor.preflightGitBranchSwitch(branchName: branchName, forRootPath: rootPath)
    }

    func switchGitBranch(
        _ request: GitBranchSwitchRequest,
        forRootPath rootPath: String,
        standardizedRootPath: String? = nil
    ) async throws -> GitBranchSwitchResult {
        let (result, context) = try await statusActor.switchGitBranch(request, forRootPath: rootPath)
        let contextKey = CheckoutPathIdentity.canonicalPathOrOriginal(standardizedRootPath ?? rootPath)
        setGitWorktreeContext(context, forStandardizedRootPath: contextKey)
        return result
    }

    /// Returns only folders that are git repositories
    var gitEnabledRootFolders: [WorkspaceRootRecord] {
        availableRootFolders.filter { folder in
            gitEnabledStatus[folder.fullPath] ?? false
        }
    }

    private func selectedChangedPaths() -> [String] {
        guard let fileManager else { return [] }
        let selected = Set(fileManager.selectedFiles.map { Self.normalizeForComparison($0.fullPath) })
        guard !selected.isEmpty else { return [] }
        return selected.intersection(unstagedFiles.map { getResolvedPath(for: $0.path) }).sorted()
    }

    // MARK: - Diff Operations (delegate to actor)

    func getDiffUsing(inclusionMode mode: GitDiffInclusionMode, vs branch: String? = nil, forceRefreshStatus: Bool = false) async -> String? {
        guard mode != .none else { return nil }
        guard let rootPath = selectedRootFolder?.fullPath else { return nil }

        let effectiveBranch = branch ?? selectedDiffBranch
        let selectedAbs: [String]
        switch mode {
        case .none:
            return nil
        case .all:
            selectedAbs = []
        case .selectedFiles:
            selectedAbs = selectedChangedPaths()
            guard !selectedAbs.isEmpty else { return nil }
        }

        return await statusActor.generateDiff(
            rootPath: rootPath,
            inclusionMode: mode,
            selectedAbsolutePaths: selectedAbs,
            vsBranch: effectiveBranch,
            forceRefreshSnapshot: forceRefreshStatus
        )
    }

    deinit {
        statusStreamTask?.cancel()
        rootUpdateTask?.cancel()
        gitContextRefreshTask?.cancel()
        pendingWindowCloseTasks.forEach { $0.cancel() }
    }

    private func getResolvedPath(for relativePath: String) -> String {
        let basePath = currentGitRootPath ?? selectedRootFolder?.fullPath
        guard let basePath else { return relativePath }
        return Self.normalizedAbsolutePath(for: relativePath, baseRootPath: basePath)
    }

    private func reconcileSelectedDiffBranchIfInvalid(against snapshot: GitStatusActor.GitStatusSnapshot) {
        guard selectedDiffBranch != "HEAD" else { return }
        let names = (snapshot.availableBranches + snapshot.availableRemoteBranches).map(\.name) + snapshot.availableTags.map(\.name)
        if !names.isEmpty, !names.contains(selectedDiffBranch) {
            selectedDiffBranch = "HEAD"
        }
    }

    // MARK: - Path Utilities

    private nonisolated static func normalizedAbsolutePath(for gitRelativePath: String, baseRootPath: String) -> String {
        let absPath = makeAbsolutePath(for: gitRelativePath, baseRootPath: baseRootPath)
        return normalizeForComparison(absPath)
    }

    private nonisolated static func makeAbsolutePath(for gitRelativePath: String, baseRootPath: String) -> String {
        if gitRelativePath.hasPrefix("/") {
            return gitRelativePath
        }

        var rel = gitRelativePath.replacingOccurrences(of: "\\", with: "/")
        if rel.hasPrefix("./") {
            rel.removeFirst(2)
        }

        // Git paths are always relative to gitRoot - just append directly
        return (baseRootPath as NSString).appendingPathComponent(rel)
    }

    private nonisolated static func normalizeForComparison(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        guard containsNonASCII(standardized) else { return standardized }
        return standardized.precomposedStringWithCanonicalMapping
    }

    private nonisolated static func containsNonASCII(_ value: String) -> Bool {
        for byte in value.utf8 where byte >= 0x80 {
            return true
        }
        return false
    }
}
