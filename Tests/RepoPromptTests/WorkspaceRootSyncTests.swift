@testable import RepoPromptApp
import RepoPromptFileSystem
import RepoPromptShared
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

@MainActor
final class WorkspaceRootSyncTests: XCTestCase {
    func testReorderRootFoldersNoOpDoesNotEmitRootChange() {
        let viewModel = WorkspaceFilesViewModel()
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(rootB)

        var changeCount = 0
        viewModel.onRootFoldersChanged = { changeCount += 1 }

        let didReorder = viewModel.reorderRootFolders(to: ["/tmp/A", "/tmp/B"])

        XCTAssertFalse(didReorder)
        XCTAssertEqual(changeCount, 0)
        XCTAssertEqual(viewModel.rootFolders.map(\.id), [rootA.id, rootB.id])
    }

    func testReorderRootFoldersEmitsOnceAndPinsSystemRootsAfterUsers() {
        let viewModel = WorkspaceFilesViewModel()
        let rootA = makeRoot(name: "A", path: "/tmp/A")
        let rootB = makeRoot(name: "B", path: "/tmp/B")
        let rootC = makeRoot(name: "C", path: "/tmp/C")
        let systemScratch = makeRoot(name: "scratch", path: "/tmp/scratch", isSystemRoot: true)
        let gitData = makeRoot(name: "_git_data", path: "/tmp/_git_data", isSystemRoot: true)
        viewModel.addRootFolder(rootA)
        viewModel.addRootFolder(rootB)
        viewModel.addRootFolder(rootC)
        viewModel.addRootFolder(gitData)
        viewModel.addRootFolder(systemScratch)

        var changeCount = 0
        viewModel.onRootFoldersChanged = { changeCount += 1 }

        let didReorder = viewModel.reorderRootFolders(to: ["/tmp/B", "/tmp/A"])

        XCTAssertTrue(didReorder)
        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(viewModel.rootFolders.map(\.id), [
            rootB.id,
            rootA.id,
            rootC.id, // user roots missing from desired order keep original relative order after desired roots
            systemScratch.id, // system roots stay after user roots
            gitData.id // _git_data pinned last among system roots
        ])
    }

    func testMovedRepoPathsMovesAdjacentRootAndDeduplicatesStandardizedPaths() {
        let moved = WorkspaceRootActions.movedRepoPaths(
            repoPaths: ["/tmp/A/../A", "/tmp/B", "/tmp/a"],
            movingRootPath: "/tmp/A",
            direction: .down
        )

        XCTAssertEqual(moved, ["/tmp/B", "/tmp/A"])
    }

    func testMovedRepoPathsUsesVisibleRootAdjacencyWhenPersistedRootsAreUnloaded() {
        let moved = WorkspaceRootActions.movedRepoPaths(
            repoPaths: ["/tmp/A", "/tmp/missing", "/tmp/B"],
            movingRootPath: "/tmp/B",
            direction: .up,
            visibleRootPaths: ["/tmp/A", "/tmp/B"]
        )

        XCTAssertEqual(moved, ["/tmp/B", "/tmp/missing", "/tmp/A"])
    }

    func testMovedRepoPathsNoOpsForMissingAndEdgeRoots() {
        let repoPaths = ["/tmp/A", "/tmp/B"]

        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/missing",
                direction: .down
            ),
            repoPaths
        )
        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/A",
                direction: .up
            ),
            repoPaths
        )
        XCTAssertEqual(
            WorkspaceRootActions.movedRepoPaths(
                repoPaths: repoPaths,
                movingRootPath: "/tmp/B",
                direction: .down
            ),
            repoPaths
        )
    }

    func testValidatedSessionSelectorFiltersSafelyWithoutDuplicateIDTrapOrRoleLeakage() {
        let viewModel = WorkspaceFilesViewModel()
        let root = makeRoot(name: "Visible", path: "/tmp/validated-ui-root")
        let file = FileViewModel(
            file: File(
                name: "Visible.swift",
                path: "/tmp/validated-ui-root/Visible.swift",
                modificationDate: Date(timeIntervalSince1970: 1)
            ),
            rootPath: root.fullPath,
            rootIdentifier: root.id,
            rootFolderPath: root.fullPath,
            fileSystemService: nil
        )
        root.addChildrenBatch([.file(file)])
        viewModel.registerRootFolderForTesting(root)

        let firstRef = WorkspaceRootRef(id: root.id, name: "First", fullPath: root.fullPath)
        let secondRef = WorkspaceRootRef(id: root.id, name: "Second", fullPath: root.fullPath)
        let validScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [firstRef, secondRef],
            physicalRoots: []
        )
        let conflictingPathScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [
                firstRef,
                WorkspaceRootRef(id: root.id, name: "Other", fullPath: "/tmp/other-root")
            ],
            physicalRoots: []
        )
        let conflictingRoleScope = WorkspaceLookupRootScope.validatedSessionBoundWorkspace(
            canonicalRoots: [firstRef],
            physicalRoots: [firstRef]
        )

        XCTAssertEqual(viewModel.getAllFileViewModels(in: validScope).map(\.id), [file.id])
        XCTAssertTrue(viewModel.getAllFileViewModels(in: conflictingPathScope).isEmpty)
        XCTAssertTrue(viewModel.getAllFileViewModels(in: conflictingRoleScope).isEmpty)
    }

    func testDefaultWorkspaceAndWindowRootsUseCESupportRoot() {
        let workspaceRoot = WorkspaceStoragePaths.defaultRoot.path
        XCTAssertTrue(workspaceRoot.contains("/Application Support/\(MCPFilesystemIdentity.current.applicationStateDirectoryName)/Workspaces"), workspaceRoot)
        XCTAssertFalse(workspaceRoot.contains("/Application Support/RepoPrompt/Workspaces"), workspaceRoot)

        let windowPath = WindowSessionStore.sessionFileURL().path
        XCTAssertTrue(windowPath.contains("/Application Support/\(MCPFilesystemIdentity.current.applicationStateDirectoryName)/windowSessions.json"), windowPath)
        XCTAssertFalse(windowPath.contains("/Application Support/RepoPrompt/windowSessions.json"), windowPath)
    }

    func testWorkspaceDecodeCreatesDefaultComposeTabAndIgnoresRemovedLegacyFields() throws {
        let workspaceID = UUID()
        let payload = """
        {
          "id": "\(workspaceID.uuidString)",
          "schemaVersion": 1,
          "dateModified": 0,
          "name": "Legacy Fields",
          "repoPaths": ["/tmp/root"],
          "presets": [],
          "lastUsed": 0,
          "selectedMetaPromptIDs": [],
          "workingFilePaths": ["/tmp/root/legacy.swift"],
          "workingExpandedFolders": ["/tmp/root"],
          "contextBuilderState": { "useOverridePrompt": true, "overridePromptText": "legacy override" },
          "discoveryInstructions": "legacy instructions",
          "discoveryAgentRaw": "codexExec",
          "composeTabs": [],
          "stashedTabs": []
        }
        """

        let decoded = try JSONDecoder().decode(WorkspaceModel.self, from: Data(payload.utf8))

        XCTAssertEqual(decoded.composeTabs.count, 1)
        XCTAssertEqual(decoded.activeComposeTabID, decoded.composeTabs[0].id)
        XCTAssertEqual(decoded.composeTabs[0].selection, StoredSelection())
        XCTAssertEqual(decoded.composeTabs[0].expandedFolders, [])
        XCTAssertEqual(decoded.composeTabs[0].contextOverrides, ContextBuilderOverrides())
        XCTAssertEqual(decoded.composeTabs[0].contextBuilder.instructions, "")
        XCTAssertTrue(decoded.normalizationRequiresSave)

        let encoded = try String(data: JSONEncoder().encode(decoded), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("workingFilePaths"), encoded)
        XCTAssertFalse(encoded.contains("contextBuilderState"), encoded)
        XCTAssertFalse(encoded.contains("discoveryInstructions"), encoded)
    }

    func testShownRootsFollowTheWorkspaceOrderAndTheBoundStore() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptRootSyncTests")
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = ["A", "B"].map { directory.appendingPathComponent($0) }
        for url in urls {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let viewModel = WorkspaceFilesViewModel()
        let workspace = WorkspaceModel(name: "Shown Roots", repoPaths: urls.map(\.path))
        let store = viewModel.workspaceFileContextStore
        await store.setRootOrder(workspace.repoPaths)
        // B loads first, but the workspace lists A first.
        try await viewModel.loadFolder(at: urls[1], for: workspace)
        try await viewModel.loadFolder(at: urls[0], for: workspace)
        XCTAssertEqual(store.shownRoots.map(\.name), ["A", "B"])
        XCTAssertEqual(store.shownRoots.map(\.id), viewModel.visibleRootFolders.map(\.id))

        let showsRoots = expectation(description: "A late reader gets the current roots")
        let showsOtherStore = expectation(description: "The reader follows the window to its new store")
        var names: [[String]] = []
        let subscription = viewModel.shownRootsPublisher.receive(on: DispatchQueue.main).sink { roots in
            names.append(roots.map(\.name))
            (names.count == 1 ? showsRoots : showsOtherStore).fulfill()
        }
        await fulfillment(of: [showsRoots], timeout: 10)
        _ = viewModel.bindFileStore(WorkspaceFileContextStore(), viewportID: nil)
        await fulfillment(of: [showsOtherStore], timeout: 10)
        XCTAssertEqual(names, [["A", "B"], []])
        subscription.cancel()
        await store.unloadRoots(ids: store.shownRoots.map(\.id))
    }

    func testRefreshWithAnOlderCopyKeepsTheCurrentRootOrder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepoPromptRootSyncTests")
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = ["A", "B"].map { directory.appendingPathComponent($0) }
        let viewModel = WorkspaceFilesViewModel()
        let store = viewModel.workspaceFileContextStore
        let olderCopy = WorkspaceModel(name: "Refresh", repoPaths: urls.map(\.path))
        for url in urls {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try await viewModel.loadFolder(at: url, for: olderCopy)
        }
        // Another window has reordered the project since this copy was taken.
        await store.setRootOrder(olderCopy.repoPaths.reversed())

        for forceRefresh in [false, true] {
            await viewModel.refreshContents(model: olderCopy, forceRefresh: forceRefresh)
            XCTAssertEqual(store.shownRoots.map(\.name), ["B", "A"])
        }
        await store.unloadRoots(ids: store.shownRoots.map(\.id))
    }

    func testWorkspaceFolderLoadConcurrencyLimitIsBounded() {
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 0), 0)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 1), 1)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 2), 2)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 4), 3)
        XCTAssertEqual(WorkspaceManagerViewModel.boundedWorkspaceRootLoadLimit(forRootCount: 12), 3)
    }

    func testWorkspaceSaveMergePreservesDiskRepoPathsWhenNoLocalRootEdit() {
        var current = WorkspaceModel(name: "Workspace", repoPaths: ["/tmp/A", "/tmp/B"])
        current.dateModified = Date(timeIntervalSince1970: 10)
        var disk = current
        disk.repoPaths = ["/tmp/B", "/tmp/A", "/tmp/C"]
        disk.dateModified = Date(timeIntervalSince1970: 20)

        let result = WorkspaceManagerViewModel.workspaceForSavePreservingDiskRepoPaths(
            current: current,
            diskWorkspace: disk,
            lastSyncedRepoPaths: ["/tmp/A", "/tmp/B"],
            modificationDate: Date(timeIntervalSince1970: 30)
        )

        XCTAssertTrue(result.preservedDiskRepoPaths)
        XCTAssertEqual(result.workspace.repoPaths, disk.repoPaths)
        XCTAssertEqual(result.workspace.dateModified, Date(timeIntervalSince1970: 30))
    }

    func testWorkspaceSaveMergeKeepsLocalRepoPathsAfterLocalRootEdit() {
        var current = WorkspaceModel(name: "Workspace", repoPaths: ["/tmp/A", "/tmp/C"])
        current.dateModified = Date(timeIntervalSince1970: 10)
        var disk = current
        disk.repoPaths = ["/tmp/A", "/tmp/B"]

        let result = WorkspaceManagerViewModel.workspaceForSavePreservingDiskRepoPaths(
            current: current,
            diskWorkspace: disk,
            lastSyncedRepoPaths: ["/tmp/A"],
            modificationDate: Date(timeIntervalSince1970: 30)
        )

        XCTAssertFalse(result.preservedDiskRepoPaths)
        XCTAssertEqual(result.workspace.repoPaths, current.repoPaths)
    }

    private func makeRoot(name: String, path: String, isSystemRoot: Bool = false) -> FolderViewModel {
        FolderViewModel(
            folder: Folder(name: name, path: path, modificationDate: Date(timeIntervalSince1970: 1)),
            rootPath: path,
            isExpanded: true,
            isSystemRoot: isSystemRoot
        )
    }
}
