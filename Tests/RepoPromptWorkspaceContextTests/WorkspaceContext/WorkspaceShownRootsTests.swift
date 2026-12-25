import Combine
import Foundation
import RepoPromptDomainRuntime
@testable import RepoPromptWorkspaceContext
import XCTest

final class WorkspaceShownRootsTests: XCTestCase {
    private let window = DomainWorkspaceViewportID.window(1)

    func testValueChangesOncePerRootChangeAndNotWhenFilesChange() async throws {
        let store = WorkspaceFileContextStore()
        let first = try makeTestDirectory()
        let second = try makeTestDirectory()
        let values = Values(store)
        await store.setRootOrder([first.path, second.path])

        // Both are loaded, the second one first, but no window has attached them yet.
        let secondLoad = try await load(second, in: store)
        let firstLoad = try await load(first, in: store)
        XCTAssertEqual(values.ids, [[]])

        await attach(secondLoad, in: store)
        await attach(firstLoad, in: store)
        let (a, b) = (firstLoad.root.id, secondLoad.root.id)
        XCTAssertEqual(values.ids, [[], [b], [a, b]])

        try "let value = 1".write(to: first.appendingPathComponent("New.swift"), atomically: true, encoding: .utf8)
        _ = try await store.materializeCatalogFileAfterDiskWrite(rootID: a, relativePath: "New.swift")
        await store.setRootOrder([first.path, second.path])
        XCTAssertEqual(values.ids.count, 3, "Files and an unchanged order must not publish roots again")

        await store.setRootOrder([second.path, first.path])
        await store.unloadRoot(id: b)
        XCTAssertEqual(values.ids, [[], [b], [a, b], [b, a], [a]])

        XCTAssertEqual(Values(store).ids, [[a]], "A late reader starts with the current roots")
        XCTAssertEqual(store.shownRoots.map(\.id), [a])
        await store.unloadRoot(id: a)
    }

    func testFoldersThatDifferOnlyInCaseKeepTheirOwnPosition() async throws {
        let store = WorkspaceFileContextStore()
        let parent = try makeTestDirectory()
        let upper = parent.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: upper, withIntermediateDirectories: true)
        let other = try makeTestDirectory()
        // `project` is only listed, because most Macs cannot hold both folders.
        await store.setRootOrder([parent.appendingPathComponent("project").path, other.path, upper.path])

        let upperLoad = try await load(upper, in: store)
        let otherLoad = try await load(other, in: store)
        await attach(upperLoad, in: store)
        await attach(otherLoad, in: store)
        XCTAssertEqual(store.shownRoots.map(\.id), [otherLoad.root.id, upperLoad.root.id])
        await store.unloadRoots(ids: store.shownRoots.map(\.id))
    }

    func testRootHeldWithoutAWindowIsShownAndStaysWhenAWindowOpens() async throws {
        let store = WorkspaceFileContextStore()
        let directory = try makeTestDirectory()
        let values = Values(store)

        let held = try await store.loadOrJoinAndRetainPrimaryRoot(
            path: directory.path,
            fileSystemSettings: WorkspaceRuntime.defaultFileSystemSettings
        )
        try await attach(load(directory, in: store), in: store)
        let worktree = try await store.loadRoot(path: makeTestDirectory().path, kind: .sessionWorktree)
        await store.releaseRootRetention(held.retention)
        XCTAssertEqual(values.ids, [[], [held.root.id]], "Worktrees and a second holder are not root changes")

        await store.detachAllRootPresentations(viewportID: window)
        XCTAssertEqual(values.ids, [[], [held.root.id], []])
        await store.unloadRoot(id: worktree.id)
    }

    private func load(
        _ directory: URL,
        in store: WorkspaceFileContextStore
    ) async throws -> WorkspaceFileContextStore.RootPresentationHandoff {
        let settings = WorkspaceRuntime.defaultFileSystemSettings
        return try await store.loadRootForPresentation(
            path: directory.path,
            respectRepoIgnore: settings.respectRepoIgnore,
            respectCursorignore: settings.respectCursorignore,
            skipSymlinks: settings.skipSymlinks,
            enableHierarchicalIgnores: settings.enableHierarchicalIgnores
        )
    }

    private func attach(
        _ handoff: WorkspaceFileContextStore.RootPresentationHandoff,
        in store: WorkspaceFileContextStore
    ) async {
        await store.settleRootPresentation(handoff, attached: true, detachIfUnowned: false, viewportID: window)
    }

    /// Records every published value. The store sends from its own executor, hence the lock.
    private final class Values: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[UUID]] = []
        private var subscription: AnyCancellable?

        var ids: [[UUID]] {
            lock.withLock { recorded }
        }

        init(_ store: WorkspaceFileContextStore) {
            subscription = store.shownRootsPublisher.sink { [weak self] roots in
                guard let self else { return }
                lock.withLock { self.recorded.append(roots.map(\.id)) }
            }
        }
    }
}
