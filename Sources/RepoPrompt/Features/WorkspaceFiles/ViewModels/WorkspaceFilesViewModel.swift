import AppKit
import Combine
import Foundation
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

struct DefaultApplicationOpener {
    typealias OpenHandler = @MainActor (URL) async -> Bool

    private let handler: OpenHandler

    init(open: @escaping OpenHandler) {
        handler = open
    }

    func open(_ url: URL) async -> Bool {
        await handler(url)
    }

    static let system = DefaultApplicationOpener { url in
        await withCheckedContinuation { continuation in
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(url, configuration: configuration) { application, error in
                if let error {
                    print("Unable to open file: \(url.path): \(error)")
                } else if application == nil {
                    print("Unable to open file: \(url.path): no application was returned")
                }
                continuation.resume(returning: error == nil && application != nil)
            }
        }
    }
}

/// Lightweight value representation of a selected file derived from `StoredSelection`.
struct WorkspaceSelectedFile: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let fullPath: String
    let relativePath: String

    var standardizedFullPath: String {
        StandardizedPath.absolute(fullPath)
    }

    var standardizedRelativePath: String {
        StandardizedPath.relative(relativePath)
    }

    init(id: UUID = UUID(), fullPath: String, relativePath: String? = nil) {
        let standardized = StandardizedPath.absolute(fullPath)
        self.id = id
        self.fullPath = standardized
        self.relativePath = relativePath.map(StandardizedPath.relative)
            ?? (standardized as NSString).lastPathComponent
    }
}

enum WorkspaceRootShellError: LocalizedError, Equatable {
    case conflictingRootShell(path: String, existingID: UUID, incomingID: UUID)

    var errorDescription: String? {
        switch self {
        case let .conflictingRootShell(path, existingID, incomingID):
            "A root shell is already attached for \(path) with id \(existingID); cannot attach root id \(incomingID)."
        }
    }
}

/// Thin window-scoped facade over `WorkspaceFileContextStore` for root lifecycle, settings, and
/// canonical `StoredSelection` access. Does not maintain a main-actor file/folder tree or checkbox mirror.
@MainActor
final class WorkspaceFilesViewModel: ObservableObject {
    enum RootKind {
        case user
        case supplementalSystem
    }

    enum RootUnloadOutcome: Equatable {
        case unloaded
        case alreadyAbsent
        case superseded
    }

    enum GitDataRootLoadError: LocalizedError, Equatable {
        case systemWorkspace(workspaceID: UUID)
        case exactRootUnavailable(path: String)

        var errorDescription: String? {
            switch self {
            case let .systemWorkspace(workspaceID):
                "Git-data roots are unavailable for system workspace \(workspaceID.uuidString)."
            case let .exactRootUnavailable(path):
                "The loaded Git-data root does not have the expected workspace Git-data identity: \(path)"
            }
        }
    }

    struct FileSystemDeltasAppliedEvent {
        let rootKey: String
        let deltas: [FileSystemDeltaDigest]
    }

    enum FileSystemDeltaDigest {
        case fileAdded(String)
        case fileRemoved(String)
        case folderAdded(String)
        case folderRemoved(String)
        case fileModified(String)
        case folderModified(String)

        var relativePath: String {
            switch self {
            case let .fileAdded(path), let .fileRemoved(path),
                 let .folderAdded(path), let .folderRemoved(path),
                 let .fileModified(path), let .folderModified(path):
                path
            }
        }
    }

    struct RestorePerfLoadedTreeCounts: Equatable {
        let rootCount: Int
        let folderCount: Int
        let fileCount: Int
    }

    #if DEBUG
        struct AppliedIndexProjectionDiagnosticsSnapshot: Equatable {
            let handledEventCount: Int
            let handledGenerationByRootID: [UUID: UInt64]
            let directFileIDLookupCount: Int
            let directFolderIDLookupCount: Int
            let directIDLookupMissCount: Int
            let canonicalResyncCount: Int
            let indexRebuildCount: Int
            let indexRebuildTotalDurationMS: Double
            let indexRebuildTraversalDurationMS: Double
            let indexRebuildVisitedFolderCount: Int
            let indexRebuildVisitedFileCount: Int
        }

        struct ApplyEditsRebaseProbePathSnapshot: Equatable {
            let handledGeneration: UInt64
            let registrationGeneration: UInt64
            let hasPendingRebaseTask: Bool
        }
    #endif

    private struct RootTeardownFlight {
        let id: UUID
        let expectedRootID: UUID
        let task: Task<RootUnloadOutcome, Never>
    }

    // MARK: - Store & Root State

    private(set) var workspaceFileContextStore: WorkspaceFileContextStore
    private let fileStoreSubject: CurrentValueSubject<WorkspaceFileContextStore, Never>
    private(set) var runtimeViewportID: DomainWorkspaceViewportID?

    @Published private(set) var rootFolders: [WorkspaceRootRecord] = []
    private(set) var workspaceFileContextRootsByRootKey: [String: WorkspaceRootRecord] = [:]
    private var preloadedWorkspaceFileContextRootsByRootKey: [String: WorkspaceRootRecord] = [:]
    private var activeRootTeardownFlightsByRootKey: [String: RootTeardownFlight] = [:]
    private var activeRootLoadCountByRootKey: [String: Int] = [:]
    private var rootLoadLifecycleGeneration: UInt64 = 0
    private var rootLoadGenerationByRootKey: [String: UInt64] = [:]
    private var currentFolderLoadingTask: Task<Void, Error>?
    private var currentFolderLoadingTaskID: UUID?

    var visibleRootFolders: [WorkspaceRootRecord] {
        rootFolders.filter { !$0.isSystemRoot }
    }

    var shownRootsPublisher: AnyPublisher<[WorkspaceRootRecord], Never> {
        fileStoreSubject
            .map(\.shownRootsPublisher)
            .switchToLatest()
            .eraseToAnyPublisher()
    }

    // MARK: - Canonical Selection Record State

    @Published private(set) var storedSelection = StoredSelection()
    @Published private(set) var selectedFiles: [WorkspaceSelectedFile] = []
    @Published private(set) var selectionSlicesByFileID: [UUID: [LineRange]] = [:]
    @Published var codemapAutoEnabled: Bool = true {
        didSet {
            guard codemapAutoEnabled != storedSelection.codemapAutoEnabled else { return }
            storedSelection = StoredSelection(
                selectedPaths: storedSelection.selectedPaths,
                manualCodemapPaths: storedSelection.manualCodemapPaths,
                slices: storedSelection.slices,
                codemapAutoEnabled: codemapAutoEnabled
            )
            bumpSelectionStateRevision()
        }
    }

    @Published private(set) var selectionStateRevision: UInt64 = 0
    private var fileIDsByStandardizedPath: [String: UUID] = [:]

    // MARK: - Settings & Publishers

    @AppStorage("fileTreeSortMethod") private var storedSortMethod: String = SortMethod.nameAscending.rawValue
    @Published var currentSortMethod: SortMethod = .nameAscending {
        didSet {
            let raw = currentSortMethod.rawValue
            if storedSortMethod != raw {
                storedSortMethod = raw
            }
        }
    }

    @Published var respectRepoIgnore: Bool = true
    @Published var respectCursorignore: Bool = true
    @Published var skipSymlinks: Bool = true
    @Published var enableHierarchicalIgnores: Bool = true
    @Published var isLoading: Bool = false

    let allFoldersUnloadedPublisher = PassthroughSubject<Void, Never>()
    let selectionClearedPublisher = PassthroughSubject<Void, Never>()
    let fileSystemChangedPublisher = PassthroughSubject<Void, Never>()
    let fileSystemDeltasAppliedPublisher = PassthroughSubject<FileSystemDeltasAppliedEvent, Never>()

    var onRootFoldersChanged: (() -> Void)?
    var onRequestRefresh: (() -> Void)?

    weak var workspaceManager: WorkspaceManagerViewModel?
    weak var selectionCoordinator: WorkspaceSelectionCoordinator?
    private(set) var currentWorkspaceID: UUID?
    var currentTabID: UUID?

    private struct AppliedSliceRebasePathKey: Hashable {
        let rootID: UUID
        let rootLifetimeID: UUID
        let standardizedFullPath: String
    }

    private var hierarchyGenerationSignature: UInt64 = 0
    private var fileSystemSettingsCancellable: AnyCancellable?
    private var selectionCoordinatorCancellable: AnyCancellable?
    private var appliedSliceRebaseGenerationByPath: [AppliedSliceRebasePathKey: UInt64] = [:]

    let alwaysReadableHomeDirectoryURL: URL
    let defaultApplicationOpener: DefaultApplicationOpener
    let settingsStore: GlobalSettingsStore
    let restorePerfRecorder: any WorkspaceRestorePerfRecording

    #if DEBUG
        private var rootLoadDidAttachRootShellHandler: (@Sendable (String, UUID) async -> Void)?
        private var rootTeardownWillUnloadStoreRootHandler: (@Sendable (String, UUID) async -> Void)?
        private var debugSliceRebaseTasksByFullPath: [String: Task<Void, Never>] = [:]
        private var debugSliceRebaseRegistrationGenerationByFullPath: [String: UInt64] = [:]
    #endif

    // MARK: - Init & Lifecycle

    init(
        alwaysReadableHomeDirectoryURL: URL? = nil,
        workspaceFileContextStore: WorkspaceFileContextStore,
        settingsStore: GlobalSettingsStore = .shared,
        defaultApplicationOpener: DefaultApplicationOpener = .system,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder()
    ) {
        self.restorePerfRecorder = restorePerfRecorder
        self.settingsStore = settingsStore
        self.alwaysReadableHomeDirectoryURL = (alwaysReadableHomeDirectoryURL ?? FileManager.default.homeDirectoryForCurrentUser).standardizedFileURL
        self.workspaceFileContextStore = workspaceFileContextStore
        fileStoreSubject = CurrentValueSubject(workspaceFileContextStore)
        self.defaultApplicationOpener = defaultApplicationOpener
        currentSortMethod = SortMethod(rawValue: storedSortMethod) ?? .nameAscending
        syncFileSystemPreferencesFromGlobalSettings()
        subscribeToFileSystemPreferenceChanges()
    }

    #if DEBUG
        convenience init(alwaysReadableHomeDirectoryURL: URL? = nil) {
            self.init(
                alwaysReadableHomeDirectoryURL: alwaysReadableHomeDirectoryURL,
                workspaceFileContextStore: WorkspaceFileContextStore()
            )
        }
    #endif

    deinit {
        currentFolderLoadingTask?.cancel()
    }

    func setWorkspaceManager(_ manager: WorkspaceManagerViewModel) {
        workspaceManager = manager
    }

    func attachSelectionCoordinator(_ coordinator: WorkspaceSelectionCoordinator) {
        selectionCoordinator = coordinator
        selectionCoordinatorCancellable?.cancel()
        selectionCoordinatorCancellable = coordinator.changes.sink { [weak self] change in
            guard let self else { return }
            guard change.tabID == nil || change.tabID == currentTabID else { return }
            installStoredSelection(change.selection)
        }
    }

    func setCurrentWorkspaceID(_ id: UUID?) {
        currentWorkspaceID = id
    }

    func setActiveTabID(_ id: UUID?) {
        currentTabID = id
    }

    func setWindowFocused(_: Bool) {}

    func currentHierarchyGenerationSignature() -> UInt64 {
        hierarchyGenerationSignature
    }

    @discardableResult
    func bindFileStore(
        _ store: WorkspaceFileContextStore,
        viewportID: DomainWorkspaceViewportID?
    ) -> WorkspaceFileContextStore {
        let previous = workspaceFileContextStore
        runtimeViewportID = viewportID
        guard previous !== store else { return previous }
        workspaceFileContextStore = store
        appliedSliceRebaseGenerationByPath.removeAll()
        fileStoreSubject.send(store)
        return previous
    }

    // MARK: - Settings

    private func syncFileSystemPreferencesFromGlobalSettings() {
        let settings = settingsStore.fileSystemSettingsSnapshot()
        respectRepoIgnore = settings.respectRepoIgnore
        respectCursorignore = settings.respectCursorignore
        skipSymlinks = settings.skipSymlinks
        enableHierarchicalIgnores = settings.enableHierarchicalIgnores
    }

    private func subscribeToFileSystemPreferenceChanges() {
        fileSystemSettingsCancellable = NotificationCenter.default
            .publisher(for: .appSettingsFileSystemPreferencesDidChange)
            .sink { [weak self] _ in
                Task { [weak self] in
                    self?.syncFileSystemPreferencesFromGlobalSettings()
                }
            }
    }

    // MARK: - Path Utilities

    func rootKey(forPath path: String) -> String {
        StandardizedPath.absolute(path)
    }

    func workspaceRootIdentity(for input: String) -> String? {
        StandardizedPath.canonicalWorkspaceRootPath(input)
    }

    func canonicalURL(for path: String, assumingDirectory: Bool = false) -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        return URL(fileURLWithPath: standardized, isDirectory: assumingDirectory)
    }

    func canonicalURL(for url: URL, assumingDirectory: Bool = false) -> URL {
        canonicalURL(for: url.path, assumingDirectory: assumingDirectory)
    }

    func workspaceRootKind(for rootKind: RootKind, url: URL) -> WorkspaceRootKind {
        switch rootKind {
        case .user:
            .primaryWorkspace
        case .supplementalSystem:
            url.lastPathComponent == "_git_data" ? .workspaceGitData : .supplementalSystem
        }
    }

    func findFileByFullPath(_ path: String) -> WorkspaceSelectedFile? {
        let standardized = StandardizedPath.absolute(path)
        guard let matchedRoot = rootFolders.first(where: { root in
            standardized == root.standardizedFullPath
                || standardized.hasPrefix(root.standardizedFullPath + "/")
        }) else {
            return nil
        }
        if let existing = selectedFiles.first(where: { $0.standardizedFullPath == standardized }) {
            return existing
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return nil
        }
        let relative = relativePath(of: standardized, under: matchedRoot.standardizedFullPath)
        return WorkspaceSelectedFile(
            id: stableFileID(forStandardizedPath: standardized),
            fullPath: standardized,
            relativePath: relative
        )
    }

    func findFile(atPath path: String) async -> WorkspaceFileRecord? {
        let standardized = StandardizedPath.absolute(path)
        if standardized.hasPrefix("/"),
           let exact = await workspaceFileContextStore.lookupPath(
               WorkspacePathLookupRequest(
                   userPath: standardized,
                   profile: .moveSourceExact,
                   rootScope: .allLoaded
               )
           )?.file
        {
            return exact
        }
        let result = await workspaceFileContextStore.lookupPath(
            WorkspacePathLookupRequest(userPath: path, rootScope: .visibleWorkspace)
        )
        return result?.file
    }

    func openFileForMarkdownLink(_ target: MarkdownFileLinkTarget) async -> Bool {
        if let record = await findFile(atPath: target.normalizedPath) {
            return await defaultApplicationOpener.open(URL(fileURLWithPath: record.standardizedFullPath))
        }
        let standardizedPath = (target.normalizedPath as NSString).standardizingPath
        guard standardizedPath.hasPrefix("/") else { return false }
        return await defaultApplicationOpener.open(URL(fileURLWithPath: standardizedPath))
    }

    // MARK: - Root Lifecycle

    func addRootFolder(_ record: WorkspaceRootRecord) {
        let key = rootKey(forPath: record.standardizedFullPath)
        workspaceFileContextRootsByRootKey[key] = record
        if let existingIndex = rootFolders.firstIndex(where: { $0.standardizedFullPath == key }) {
            rootFolders[existingIndex] = record
        } else {
            rootFolders.append(record)
        }
        publishRootFoldersChanged()
    }

    @discardableResult
    func attachRootShell(
        for rootRecord: WorkspaceRootRecord,
        workspaceID: UUID?
    ) throws -> WorkspaceRootRecord {
        let key = rootKey(forPath: rootRecord.standardizedFullPath)
        if let existing = rootFolders.first(where: { $0.standardizedFullPath == key }) {
            guard existing.id == rootRecord.id else {
                throw WorkspaceRootShellError.conflictingRootShell(
                    path: key,
                    existingID: existing.id,
                    incomingID: rootRecord.id
                )
            }
            workspaceFileContextRootsByRootKey[key] = rootRecord
            return existing
        }
        if let workspaceID, currentWorkspaceID == nil {
            currentWorkspaceID = workspaceID
        }
        workspaceFileContextRootsByRootKey[key] = rootRecord
        preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: key)
        rootFolders.append(rootRecord)
        publishRootFoldersChanged()
        return rootRecord
    }

    func detachRootShell(id rootID: UUID, dropSelections shouldDropSelections: Bool = false) {
        guard let index = rootFolders.firstIndex(where: { $0.id == rootID }) else { return }
        let removed = rootFolders.remove(at: index)
        let key = rootKey(forPath: removed.standardizedFullPath)
        if workspaceFileContextRootsByRootKey[key]?.id == rootID {
            workspaceFileContextRootsByRootKey.removeValue(forKey: key)
        }
        if preloadedWorkspaceFileContextRootsByRootKey[key]?.id == rootID {
            preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: key)
        }
        appliedSliceRebaseGenerationByPath = appliedSliceRebaseGenerationByPath.filter { $0.key.rootID != rootID }
        if shouldDropSelections {
            dropSelections(underFolderFullPath: removed.standardizedFullPath)
        }
        publishRootFoldersChanged()
        if rootFolders.isEmpty {
            allFoldersUnloadedPublisher.send()
        }
    }

    func dropSelections(underFolderFullPath folderFullPath: String) {
        let standardizedFolderFullPath = StandardizedPath.absolute(folderFullPath)
        let nextSelectedPaths = storedSelection.selectedPaths.filter { path in
            !StandardizedPath.isDescendant(StandardizedPath.absolute(path), of: standardizedFolderFullPath)
        }
        let nextManualCodemapPaths = storedSelection.manualCodemapPaths.filter { path in
            !StandardizedPath.isDescendant(StandardizedPath.absolute(path), of: standardizedFolderFullPath)
        }
        let nextSlices = storedSelection.slices.filter { path, _ in
            !StandardizedPath.isDescendant(StandardizedPath.absolute(path), of: standardizedFolderFullPath)
        }
        let removedSelectedFiles = selectedFiles.contains {
            StandardizedPath.isDescendant($0.standardizedFullPath, of: standardizedFolderFullPath)
        }
        guard removedSelectedFiles
            || nextSelectedPaths.count != storedSelection.selectedPaths.count
            || nextManualCodemapPaths.count != storedSelection.manualCodemapPaths.count
            || nextSlices.count != storedSelection.slices.count
        else { return }
        installStoredSelection(StoredSelection(
            selectedPaths: nextSelectedPaths,
            manualCodemapPaths: nextManualCodemapPaths,
            slices: nextSlices,
            codemapAutoEnabled: storedSelection.codemapAutoEnabled
        ))
    }

    func ownsActiveVisibleRootShell(rootID: UUID) -> Bool {
        if rootFolders.contains(where: { $0.id == rootID }) {
            return true
        }
        return preloadedWorkspaceFileContextRootsByRootKey.values.contains(where: { $0.id == rootID })
    }

    func registerPreloadedWorkspaceRoot(_ root: WorkspaceRootRecord) {
        preloadedWorkspaceFileContextRootsByRootKey[rootKey(forPath: root.standardizedFullPath)] = root
    }

    func detachRootPresentationsIfUnowned(ids: [UUID]) async {
        let unowned = ids.filter { !ownsActiveVisibleRootShell(rootID: $0) }
        guard !unowned.isEmpty else { return }
        await workspaceFileContextStore.detachRootPresentations(ids: unowned, viewportID: runtimeViewportID)
    }

    func settleRootPresentation(
        _ presentation: WorkspaceFileContextStore.RootPresentationHandoff,
        attached: Bool,
        mayDetach: Bool = true
    ) async {
        let isCurrentStore = workspaceFileContextStore === presentation.store
        await presentation.store.settleRootPresentation(
            presentation,
            attached: attached && isCurrentStore,
            detachIfUnowned: !isCurrentStore || (mayDetach && !ownsActiveVisibleRootShell(rootID: presentation.root.id)),
            viewportID: runtimeViewportID
        )
    }

    func loadFolder(
        at url: URL,
        for workspace: WorkspaceModel,
        freshStart: Bool = false,
        rootKind: RootKind = .user,
        refreshRootFolderStateAfterLoad _: Bool = true
    ) async throws {
        if freshStart {
            await detachAllRootFolderPresentations()
        }
        let stdURL = canonicalURL(for: url, assumingDirectory: true)
        let key = rootKey(forPath: stdURL.path)
        isLoading = true

        // A same-key identity-pinned teardown owns this path until its Store unload settles.
        let lifecycleGeneration = rootLoadLifecycleGeneration
        while let flight = activeRootTeardownFlightsByRootKey[key] {
            _ = await flight.task.value
        }
        guard !Task.isCancelled, rootLoadLifecycleGeneration == lifecycleGeneration else {
            if currentFolderLoadingTaskID == nil {
                isLoading = false
            }
            throw CancellationError()
        }

        if workspaceFileContextRootsByRootKey[key] != nil {
            if currentFolderLoadingTaskID == nil {
                isLoading = false
            }
            return
        }

        let rootGeneration = (rootLoadGenerationByRootKey[key] ?? 0) &+ 1
        rootLoadGenerationByRootKey[key] = rootGeneration
        activeRootLoadCountByRootKey[key, default: 0] += 1
        defer {
            if let count = activeRootLoadCountByRootKey[key], count > 1 {
                activeRootLoadCountByRootKey[key] = count - 1
            } else {
                activeRootLoadCountByRootKey.removeValue(forKey: key)
            }
        }
        let store = workspaceFileContextStore
        let loadTaskID = UUID()
        let isSystemRoot = rootKind == .supplementalSystem
        let storeRootKind = workspaceRootKind(for: rootKind, url: stdURL)
        currentWorkspaceID = workspace.id

        let loadTask = Task<Void, Error> {
            var pendingPresentation: WorkspaceFileContextStore.RootPresentationHandoff?
            var attachedRecord: WorkspaceRootRecord?
            do {
                let presentation = try await store.loadRootForPresentation(
                    path: stdURL.path,
                    isSystemRoot: isSystemRoot,
                    kind: storeRootKind,
                    respectRepoIgnore: isSystemRoot ? false : respectRepoIgnore,
                    respectCursorignore: isSystemRoot ? false : respectCursorignore,
                    skipSymlinks: skipSymlinks,
                    enableHierarchicalIgnores: isSystemRoot ? false : enableHierarchicalIgnores,
                    cancellationOwnerID: loadTaskID
                )
                pendingPresentation = presentation
                guard !Task.isCancelled,
                      rootLoadLifecycleGeneration == lifecycleGeneration,
                      rootLoadGenerationByRootKey[key] == rootGeneration,
                      workspaceFileContextStore === store
                else {
                    throw CancellationError()
                }
                let attached = try attachRootShell(for: presentation.root, workspaceID: workspace.id)
                attachedRecord = attached
                if rootKind == .user {
                    reorderRootFolders(to: workspace.repoPaths)
                }
                await settleRootPresentation(presentation, attached: true, mayDetach: false)
                pendingPresentation = nil
                #if DEBUG
                    if let rootLoadDidAttachRootShellHandler {
                        await rootLoadDidAttachRootShellHandler(key, attached.id)
                    }
                #endif
                guard !Task.isCancelled,
                      rootLoadLifecycleGeneration == lifecycleGeneration,
                      rootLoadGenerationByRootKey[key] == rootGeneration,
                      workspaceFileContextStore === store
                else {
                    throw CancellationError()
                }
                try await performPostCatalogRootWork(for: attached, workspace: workspace, rootKind: rootKind)
                if currentFolderLoadingTaskID == loadTaskID {
                    isLoading = false
                }
            } catch {
                let lifecycleCurrent = rootLoadLifecycleGeneration == lifecycleGeneration
                let rootGenerationCurrent = rootLoadGenerationByRootKey[key] == rootGeneration
                let loadedRootIsCurrent = attachedRecord.map {
                    workspaceFileContextRootsByRootKey[key]?.id == $0.id
                } ?? false
                if error is FileSystemWatcherActivationError,
                   lifecycleCurrent,
                   rootGenerationCurrent,
                   loadedRootIsCurrent
                {
                    if currentFolderLoadingTaskID == loadTaskID {
                        isLoading = false
                    }
                    return
                }
                let hasNewerShellInNewerLifecycle = !lifecycleCurrent
                    && workspaceFileContextRootsByRootKey[key] != nil
                let canCleanSharedRootState = rootGenerationCurrent
                    && (lifecycleCurrent || !hasNewerShellInNewerLifecycle)
                if canCleanSharedRootState {
                    await store.cancelRootLoad(path: stdURL.path, ownerID: loadTaskID)
                }
                if let pendingPresentation {
                    await settleRootPresentation(
                        pendingPresentation,
                        attached: false,
                        mayDetach: canCleanSharedRootState
                    )
                } else if let attachedRecord, canCleanSharedRootState,
                          workspaceFileContextRootsByRootKey[key]?.id == attachedRecord.id
                {
                    detachRootShell(id: attachedRecord.id)
                    await detachRootPresentationsIfUnowned(ids: [attachedRecord.id])
                }
                if currentFolderLoadingTaskID == loadTaskID {
                    isLoading = false
                }
                throw error
            }
        }
        currentFolderLoadingTask = loadTask
        currentFolderLoadingTaskID = loadTaskID
        defer {
            if currentFolderLoadingTaskID == loadTaskID {
                currentFolderLoadingTask = nil
                currentFolderLoadingTaskID = nil
            }
        }
        try await withTaskCancellationHandler {
            try await loadTask.value
        } onCancel: {
            loadTask.cancel()
            Task { [weak self] in
                await self?.cancelFolderLoadIfOwned(
                    loadTaskID: loadTaskID,
                    rootKey: key,
                    rootGeneration: rootGeneration,
                    store: store,
                    path: stdURL.path
                )
            }
        }
    }

    private func cancelFolderLoadIfOwned(
        loadTaskID: UUID,
        rootKey: String,
        rootGeneration: UInt64,
        store: WorkspaceFileContextStore,
        path: String
    ) async {
        if currentFolderLoadingTaskID == loadTaskID {
            currentFolderLoadingTask?.cancel()
        }
        guard rootLoadGenerationByRootKey[rootKey] == rootGeneration else { return }
        await store.cancelRootLoad(path: path, ownerID: loadTaskID)
    }

    func performPostCatalogRootWork(
        for rootRecord: WorkspaceRootRecord,
        workspace: WorkspaceModel,
        rootKind _: RootKind
    ) async throws {
        let key = rootKey(forPath: rootRecord.standardizedFullPath)
        guard workspaceFileContextRootsByRootKey[key]?.id == rootRecord.id else { return }
        setCurrentWorkspaceID(workspace.id)
        try await workspaceFileContextStore.startWatchingRoot(id: rootRecord.id)
    }

    func loadSupplementalRoot(
        at url: URL,
        for workspace: WorkspaceModel,
        refreshRootFolderStateAfterLoad: Bool = true
    ) async throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        try await loadFolder(
            at: url,
            for: workspace,
            freshStart: false,
            rootKind: .supplementalSystem,
            refreshRootFolderStateAfterLoad: refreshRootFolderStateAfterLoad
        )
    }

    func ensureGitDataRootLoaded(
        workspace: WorkspaceModel,
        workspaceManager: WorkspaceManagerViewModel,
        refreshRootFolderStateAfterLoad: Bool = true
    ) async throws -> WorkspaceRootRef {
        guard workspace.isSystemWorkspace == false else {
            throw GitDataRootLoadError.systemWorkspace(workspaceID: workspace.id)
        }
        let gitDataURL = workspaceManager.gitDataDirectory(for: workspace)
        let key = rootKey(forPath: gitDataURL.path)
        if workspaceFileContextRootsByRootKey[key] == nil {
            try await loadSupplementalRoot(
                at: gitDataURL,
                for: workspace,
                refreshRootFolderStateAfterLoad: refreshRootFolderStateAfterLoad
            )
        }
        guard let exactRoot = await workspaceFileContextStore.exactRootRef(
            path: gitDataURL.path,
            kind: .workspaceGitData
        ) else {
            throw GitDataRootLoadError.exactRootUnavailable(path: gitDataURL.path)
        }
        return exactRoot
    }

    func unloadRootFolder(_ root: WorkspaceRootRecord) async {
        _ = await unloadRootFolder(
            WorkspaceRootRef(id: root.id, name: root.name, fullPath: root.fullPath),
            kind: root.kind
        )
    }

    @discardableResult
    func unloadRootFolder(
        _ rootRef: WorkspaceRootRef,
        kind: WorkspaceRootKind = .primaryWorkspace
    ) async -> RootUnloadOutcome {
        let key = rootKey(forPath: rootRef.standardizedFullPath)
        while let existing = activeRootTeardownFlightsByRootKey[key] {
            if existing.expectedRootID == rootRef.id {
                return await existing.task.value
            }
            _ = await existing.task.value
        }

        let flightID = UUID()
        let task = Task<RootUnloadOutcome, Never> {
            await self.performRootTeardown(
                expected: rootRef,
                kind: kind,
                rootKey: key,
                flightID: flightID
            )
        }
        activeRootTeardownFlightsByRootKey[key] = RootTeardownFlight(
            id: flightID,
            expectedRootID: rootRef.id,
            task: task
        )
        return await task.value
    }

    private func performRootTeardown(
        expected: WorkspaceRootRef,
        kind: WorkspaceRootKind,
        rootKey: String,
        flightID: UUID
    ) async -> RootUnloadOutcome {
        defer {
            if activeRootTeardownFlightsByRootKey[rootKey]?.id == flightID {
                activeRootTeardownFlightsByRootKey.removeValue(forKey: rootKey)
            }
        }
        let standardizedRootPath = expected.standardizedFullPath
        let admitted = await workspaceFileContextStore.rootRecords(forRootFolderPaths: [standardizedRootPath]).first
        if let admitted, admitted.id != expected.id || admitted.kind != kind {
            return .superseded
        }
        if admitted == nil, activeRootLoadCountByRootKey[rootKey] != nil {
            return .superseded
        }
        guard !rootKeyHasOtherLifetime(rootKey, expectedRootID: expected.id) else {
            return .superseded
        }

        let hasMatchingShell = rootFolders.contains { $0.standardizedFullPath == rootKey && $0.id == expected.id }
        if admitted == nil,
           !hasMatchingShell,
           workspaceFileContextRootsByRootKey[rootKey]?.id != expected.id,
           preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id != expected.id
        {
            return .alreadyAbsent
        }

        rootLoadGenerationByRootKey[rootKey] = (rootLoadGenerationByRootKey[rootKey] ?? 0) &+ 1
        if hasMatchingShell {
            detachRootShell(id: expected.id, dropSelections: true)
        } else {
            if workspaceFileContextRootsByRootKey[rootKey]?.id == expected.id {
                workspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
            }
            if preloadedWorkspaceFileContextRootsByRootKey[rootKey]?.id == expected.id {
                preloadedWorkspaceFileContextRootsByRootKey.removeValue(forKey: rootKey)
            }
            dropSelections(underFolderFullPath: standardizedRootPath)
        }

        #if DEBUG
            if let rootTeardownWillUnloadStoreRootHandler {
                await rootTeardownWillUnloadStoreRootHandler(rootKey, expected.id)
            }
        #endif

        if let current = await workspaceFileContextStore.rootRecords(forRootFolderPaths: [standardizedRootPath]).first {
            if current.id == expected.id, current.kind == kind {
                await workspaceFileContextStore.unloadRoot(id: expected.id)
                return .unloaded
            }
            return .superseded
        }
        return .alreadyAbsent
    }

    private func rootKeyHasOtherLifetime(_ rootKey: String, expectedRootID: UUID) -> Bool {
        if let shell = rootFolders.first(where: { $0.standardizedFullPath == rootKey }), shell.id != expectedRootID {
            return true
        }
        if let cached = workspaceFileContextRootsByRootKey[rootKey], cached.id != expectedRootID {
            return true
        }
        if let preloaded = preloadedWorkspaceFileContextRootsByRootKey[rootKey], preloaded.id != expectedRootID {
            return true
        }
        return false
    }

    func unloadRootFolderPath(_ path: String) async {
        let key = rootKey(forPath: canonicalURL(for: path, assumingDirectory: true).path)
        if let attached = workspaceFileContextRootsByRootKey[key] {
            await unloadRootFolder(attached)
            return
        }
        if let storeRoot = await workspaceFileContextStore.roots().first(where: { $0.standardizedFullPath == key }) {
            await unloadRootFolder(storeRoot)
        }
    }

    func unloadAllRootFolders() async {
        await clearAllRootPresentations(preservingRetainedLifetimes: false)
    }

    func detachAllRootFolderPresentations() async {
        await clearAllRootPresentations(preservingRetainedLifetimes: true)
    }

    private func clearAllRootPresentations(preservingRetainedLifetimes: Bool) async {
        rootLoadLifecycleGeneration &+= 1
        currentFolderLoadingTask?.cancel()
        currentFolderLoadingTask = nil
        currentFolderLoadingTaskID = nil
        isLoading = false

        let rootIDs = Array(Set(
            rootFolders.map(\.id)
                + workspaceFileContextRootsByRootKey.values.map(\.id)
                + preloadedWorkspaceFileContextRootsByRootKey.values.map(\.id)
        ))
        rootFolders.removeAll()
        workspaceFileContextRootsByRootKey.removeAll()
        preloadedWorkspaceFileContextRootsByRootKey.removeAll()
        appliedSliceRebaseGenerationByPath.removeAll()
        publishRootFoldersChanged()
        allFoldersUnloadedPublisher.send()

        if preservingRetainedLifetimes {
            if let runtimeViewportID {
                await workspaceFileContextStore.detachAllRootPresentations(viewportID: runtimeViewportID)
            } else if !rootIDs.isEmpty {
                await workspaceFileContextStore.detachRootPresentations(ids: rootIDs)
            }
        } else if !rootIDs.isEmpty {
            await workspaceFileContextStore.unloadRoots(ids: rootIDs)
        }

        // Identity-pinned teardowns own their Store unloads; join them before returning.
        while let flight = activeRootTeardownFlightsByRootKey.values.first {
            _ = await flight.task.value
        }
    }

    @discardableResult
    func reorderRootFolders(to desiredOrder: [String]) -> Bool {
        let canonical: (String) -> String = { ($0 as NSString).standardizingPath.lowercased() }
        let systemRoots = orderedSystemRoots(rootFolders.filter(\.isSystemRoot))
        var userRoots = rootFolders.filter { !$0.isSystemRoot }

        var seen = Set<String>()
        var desiredKeys: [String] = []
        for path in desiredOrder {
            let key = canonical(path)
            if seen.insert(key).inserted {
                desiredKeys.append(key)
            }
        }

        var reorderedUsers: [WorkspaceRootRecord] = []
        for key in desiredKeys {
            if let index = userRoots.firstIndex(where: { canonical($0.standardizedFullPath) == key }) {
                reorderedUsers.append(userRoots.remove(at: index))
            }
        }
        reorderedUsers.append(contentsOf: userRoots)

        let next = reorderedUsers + systemRoots
        guard next.map(\.id) != rootFolders.map(\.id) else { return false }
        rootFolders = next
        publishRootFoldersChanged()
        return true
    }

    private func orderedSystemRoots(_ roots: [WorkspaceRootRecord]) -> [WorkspaceRootRecord] {
        let nonGitData = roots.filter { $0.name != "_git_data" }
        let gitData = roots.filter { $0.name == "_git_data" }
        return nonGitData + gitData
    }

    func refreshContents(model: WorkspaceModel, forceRefresh _: Bool = false) async {
        let existingShown = workspaceFileContextStore.shownRoots
        if existingShown.isEmpty, !model.repoPaths.isEmpty {
            await workspaceFileContextStore.setRootOrder(model.repoPaths)
        }
        fileSystemChangedPublisher.send()
    }

    func refreshRootFolderState() {}

    func cancelAllLoadingTasks() {
        rootLoadLifecycleGeneration &+= 1
        currentFolderLoadingTask?.cancel()
        currentFolderLoadingTask = nil
        currentFolderLoadingTaskID = nil
        isLoading = false
    }

    private func publishRootFoldersChanged() {
        hierarchyGenerationSignature &+= 1
        onRootFoldersChanged?()
    }

    // MARK: - Canonical Selection Operations (No TREE Mirror)

    func snapshotSelection() -> StoredSelection {
        storedSelection
    }

    func applyStoredSelection(_ stored: StoredSelection) async {
        installStoredSelection(stored)
    }

    func clearSelection() async {
        let next = StoredSelection(
            selectedPaths: [],
            manualCodemapPaths: [],
            slices: [:],
            codemapAutoEnabled: storedSelection.codemapAutoEnabled
        )
        installStoredSelection(next)
        if let selectionCoordinator {
            _ = await selectionCoordinator.persistActiveSelection(next, source: .runtimeMutation, mirrorToUI: false)
        }
        selectionClearedPublisher.send()
    }

    func selectFiles(withPaths paths: [String], allowEmpty: Bool = false, clear: Bool = true) async {
        if paths.isEmpty, !allowEmpty {
            return
        }
        let next = await resolveFileSelection(paths, clear: clear)
        await applyResolvedFileSelection(next)
    }

    func resolveFileSelection(_ paths: [String], clear: Bool = true) async -> StoredSelection {
        var nextPaths: [String] = clear ? [] : storedSelection.selectedPaths
        var existingSet = Set(nextPaths.map(StandardizedPath.absolute))
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let resolvedPath: String = if trimmed.hasPrefix("/") {
                StandardizedPath.absolute(trimmed)
            } else if let record = await findFile(atPath: trimmed) {
                record.standardizedFullPath
            } else {
                StandardizedPath.absolute(trimmed)
            }
            if existingSet.insert(resolvedPath).inserted {
                nextPaths.append(resolvedPath)
            }
        }
        return StoredSelection(
            selectedPaths: nextPaths,
            manualCodemapPaths: clear ? [] : storedSelection.manualCodemapPaths,
            slices: clear ? [:] : storedSelection.slices,
            codemapAutoEnabled: storedSelection.codemapAutoEnabled
        )
    }

    func applyResolvedFileSelection(_ next: StoredSelection) async {
        let identity = selectionCoordinator?.activeSelectionIdentity()
        installStoredSelection(next)
        if let selectionCoordinator, let identity, selectionCoordinator.activeSelectionIdentity() == identity {
            _ = await selectionCoordinator.persistSelection(next, for: identity, source: .runtimeMutation, mirrorToUIIfActive: false)
        }
    }

    func selectPath(_ path: String, kind _: MentionKind?) {
        let standardized = StandardizedPath.absolute(path)
        guard !storedSelection.selectedPaths.contains(where: { StandardizedPath.absolute($0) == standardized }) else {
            return
        }
        let next = StoredSelection(
            selectedPaths: storedSelection.selectedPaths + [standardized],
            manualCodemapPaths: storedSelection.manualCodemapPaths,
            slices: storedSelection.slices,
            codemapAutoEnabled: storedSelection.codemapAutoEnabled
        )
        installStoredSelection(next)
    }

    func deselectPath(_ path: String, kind _: MentionKind?) {
        let standardized = StandardizedPath.absolute(path)
        var slices = storedSelection.slices
        slices.removeValue(forKey: standardized)
        let next = StoredSelection(
            selectedPaths: storedSelection.selectedPaths.filter { StandardizedPath.absolute($0) != standardized },
            manualCodemapPaths: storedSelection.manualCodemapPaths,
            slices: slices,
            codemapAutoEnabled: storedSelection.codemapAutoEnabled
        )
        installStoredSelection(next)
    }

    func setFileToggled(_ file: WorkspaceSelectedFile, isToggled: Bool) {
        if isToggled {
            selectPath(file.standardizedFullPath, kind: .file)
        } else {
            deselectPath(file.standardizedFullPath, kind: .file)
        }
    }

    func isFileSelected(_ requestedPath: String) -> Bool {
        let trimmed = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedFullPaths = selectedFiles.map(\.fullPath)
        return String.findClosestPath(trimmed, among: selectedFullPaths) != nil
    }

    func onActiveTabChangedFast(_ tab: ComposeTabState) {
        setActiveTabID(tab.id)
        installStoredSelection(tab.selection)
    }

    func onActiveTabChangedHeavy(for tabID: UUID, selection: StoredSelection) async {
        guard currentTabID == nil || currentTabID == tabID else { return }
        installStoredSelection(selection)
    }

    func hydrateSlicesForActiveTab(from tabSelection: StoredSelection) async {
        installStoredSelection(tabSelection)
    }

    func withDeferredSelectionSliceSnapshotRebuild<T>(
        reason _: String,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await operation()
    }

    func waitForPendingSliceRebasesAndCaptureFence(
        affectingCandidatePaths candidatePaths: [String]
    ) async -> WorkspaceSliceRebaseFence {
        var registrationGenerationsByFullPath: [String: UInt64] = [:]
        var unresolvedPaths = Set<String>()

        for rawPath in candidatePaths {
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let standardized = StandardizedPath.absolute(trimmed)
            #if DEBUG
                if let task = debugSliceRebaseTasksByFullPath[standardized] {
                    await task.value
                }
                if let debugGeneration = debugSliceRebaseRegistrationGenerationByFullPath[standardized] {
                    registrationGenerationsByFullPath[standardized] = debugGeneration
                }
            #endif
            guard standardized.hasPrefix("/") else {
                unresolvedPaths.insert(trimmed)
                continue
            }
            if let state = await workspaceFileContextStore.sliceRebasePathState(fullPath: standardized),
               state.appliedIndexGeneration > 0
            {
                let pathKey = AppliedSliceRebasePathKey(
                    rootID: state.rootID,
                    rootLifetimeID: state.rootLifetimeID,
                    standardizedFullPath: standardized
                )
                let afterGeneration = appliedSliceRebaseGenerationByPath[pathKey] ?? 0
                let summaries = await workspaceFileContextStore.waitForSliceRebaseWorkerSummaries(
                    rootID: state.rootID,
                    rootLifetimeID: state.rootLifetimeID,
                    afterGeneration: afterGeneration,
                    throughGeneration: state.appliedIndexGeneration
                )
                let latestGeneration = max(
                    afterGeneration,
                    summaries.last?.generation ?? state.appliedIndexGeneration
                )
                registrationGenerationsByFullPath[standardized] = max(
                    registrationGenerationsByFullPath[standardized] ?? 0,
                    latestGeneration
                )
                if let workspaceManager,
                   let worker = await workspaceFileContextStore.sliceRebaseWorkerIfStarted()
                {
                    for summary in summaries {
                        for fileChange in summary.rebasedFiles where fileChange.fullPath == standardized {
                            let oldText = fileChange.sourceSnapshot?.text ?? fileChange.loadedSnapshot.text
                            let newText = fileChange.loadedSnapshot.text
                            await workspaceManager.rebaseSlicesForFileAcrossTabs(
                                fullPath: fileChange.fullPath,
                                change: .init(
                                    filePath: fileChange.fullPath,
                                    source: fileChange.sourceSnapshot?.modificationTime ?? fileChange.loadedSnapshot.modificationTime,
                                    loaded: fileChange.loadedSnapshot.modificationTime
                                ),
                                asyncTransform: { _, currentRanges in
                                    await worker.rebaseRangesOffMain(
                                        oldText: oldText,
                                        newText: newText,
                                        oldRanges: currentRanges
                                    )
                                }
                            )
                        }
                    }
                    appliedSliceRebaseGenerationByPath[pathKey] = max(
                        appliedSliceRebaseGenerationByPath[pathKey] ?? 0,
                        latestGeneration
                    )
                }
            } else if registrationGenerationsByFullPath[standardized] == nil {
                registrationGenerationsByFullPath[standardized] = 0
            }
        }

        return WorkspaceSliceRebaseFence(
            registrationGenerationsByFullPath: registrationGenerationsByFullPath,
            unresolvedCandidatePaths: unresolvedPaths
        )
    }

    func isSliceRebaseFenceCurrent(_ fence: WorkspaceSliceRebaseFence) -> Bool {
        guard fence.unresolvedCandidatePaths.isEmpty else { return false }
        #if DEBUG
            for (fullPath, capturedGeneration) in fence.registrationGenerationsByFullPath {
                if debugSliceRebaseTasksByFullPath[fullPath] != nil {
                    return false
                }
                if let debugGen = debugSliceRebaseRegistrationGenerationByFullPath[fullPath],
                   debugGen != capturedGeneration
                {
                    return false
                }
            }
        #endif
        return true
    }

    private func installStoredSelection(_ stored: StoredSelection) {
        let normalizedPaths = stored.selectedPaths.map(StandardizedPath.absolute)
        let normalizedSlices = StoredSelectionPathNormalization.standardizedSlices(stored.slices)
        let next = StoredSelection(
            selectedPaths: normalizedPaths,
            manualCodemapPaths: stored.manualCodemapPaths.map(StandardizedPath.absolute),
            slices: normalizedSlices,
            codemapAutoEnabled: stored.codemapAutoEnabled
        )
        storedSelection = next
        if codemapAutoEnabled != next.codemapAutoEnabled {
            codemapAutoEnabled = next.codemapAutoEnabled
        }
        selectedFiles = normalizedPaths.map { path in
            let root = rootFolders.first {
                path == $0.standardizedFullPath || path.hasPrefix($0.standardizedFullPath + "/")
            }
            let relative = root.map { relativePath(of: path, under: $0.standardizedFullPath) }
                ?? (path as NSString).lastPathComponent
            return WorkspaceSelectedFile(
                id: stableFileID(forStandardizedPath: path),
                fullPath: path,
                relativePath: relative
            )
        }
        var nextSlicesByID: [UUID: [LineRange]] = [:]
        for (path, ranges) in normalizedSlices where !ranges.isEmpty {
            nextSlicesByID[stableFileID(forStandardizedPath: path)] = ranges
        }
        if selectionSlicesByFileID != nextSlicesByID {
            selectionSlicesByFileID = nextSlicesByID
        }
        bumpSelectionStateRevision()
    }

    private func stableFileID(forStandardizedPath standardizedPath: String) -> UUID {
        if let existing = fileIDsByStandardizedPath[standardizedPath] {
            return existing
        }
        let created = UUID()
        fileIDsByStandardizedPath[standardizedPath] = created
        return created
    }

    private func relativePath(of standardizedFullPath: String, under standardizedRootPath: String) -> String {
        guard standardizedFullPath.hasPrefix(standardizedRootPath + "/") else {
            return (standardizedFullPath as NSString).lastPathComponent
        }
        return StandardizedPath.relative(String(standardizedFullPath.dropFirst(standardizedRootPath.count + 1)))
    }

    private func bumpSelectionStateRevision() {
        selectionStateRevision &+= 1
    }

    // MARK: - Diagnostics & Testing Hooks

    func restorePerfLoadedTreeCounts() -> RestorePerfLoadedTreeCounts {
        RestorePerfLoadedTreeCounts(
            rootCount: rootFolders.count,
            folderCount: 0,
            fileCount: 0
        )
    }

    #if DEBUG
        var currentTabIDForDebugOwnerTrace: UUID? {
            currentTabID
        }

        func setRootLoadDidAttachRootShellHandler(_ handler: (@Sendable (String, UUID) async -> Void)?) {
            rootLoadDidAttachRootShellHandler = handler
        }

        func setRootTeardownWillUnloadStoreRootHandler(_ handler: (@Sendable (String, UUID) async -> Void)?) {
            rootTeardownWillUnloadStoreRootHandler = handler
        }

        func waitForPendingPresentationTasks() async {}

        func debugRegisterSliceRebaseTask(
            fullPath: String,
            operation: @escaping @MainActor () async -> Void
        ) {
            let standardized = StandardizedPath.absolute(fullPath)
            debugSliceRebaseTasksByFullPath[standardized]?.cancel()
            debugSliceRebaseRegistrationGenerationByFullPath[standardized, default: 0] &+= 1
            let task = Task { [weak self] in
                await operation()
                self?.debugSliceRebaseTasksByFullPath.removeValue(forKey: standardized)
            }
            debugSliceRebaseTasksByFullPath[standardized] = task
        }

        func debugApplyEditsRebaseProbePathSnapshot(
            fullPath: String,
            rootID _: UUID
        ) -> ApplyEditsRebaseProbePathSnapshot {
            let standardized = StandardizedPath.absolute(fullPath)
            return ApplyEditsRebaseProbePathSnapshot(
                handledGeneration: 0,
                registrationGeneration: debugSliceRebaseRegistrationGenerationByFullPath[standardized, default: 0],
                hasPendingRebaseTask: debugSliceRebaseTasksByFullPath[standardized] != nil
            )
        }

        func debugWaitForAppliedIndexGeneration(
            rootID: UUID,
            targetGeneration: UInt64,
            deadline _: ContinuousClock.Instant
        ) async -> Bool {
            _ = await workspaceFileContextStore.waitForSliceRebaseWorker(
                rootID: rootID,
                throughGeneration: targetGeneration
            )
            return true
        }

        func appliedIndexProjectionDiagnosticsSnapshot() -> AppliedIndexProjectionDiagnosticsSnapshot {
            AppliedIndexProjectionDiagnosticsSnapshot(
                handledEventCount: 0,
                handledGenerationByRootID: [:],
                directFileIDLookupCount: 0,
                directFolderIDLookupCount: 0,
                directIDLookupMissCount: 0,
                canonicalResyncCount: 0,
                indexRebuildCount: 0,
                indexRebuildTotalDurationMS: 0,
                indexRebuildTraversalDurationMS: 0,
                indexRebuildVisitedFolderCount: 0,
                indexRebuildVisitedFileCount: 0
            )
        }
    #endif
}
