import Dispatch
import Foundation
import os
import RepoPromptFoundation
@testable import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import XCTest

final class WorkspaceSliceRebaseWorkerTests: XCTestCase {
    private let sampleLines = (1 ... 12).map { "line \($0)" }.joined(separator: "\n")

    func testHiddenSessionRenameMovesSlicesWithNoWindowOpen() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let fileURL = fixture.hiddenRootURL.appendingPathComponent("Original.swift")
        try Data(sampleLines.utf8).write(to: fileURL)

        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        let initialRanges = [LineRange(start: 5, end: 6)]
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: root.standardizedFullPath,
            scope: scope,
            relativePath: "Original.swift",
            content: sampleLines,
            ranges: initialRanges
        )

        try await store.moveFile(rootID: root.id, from: "Original.swift", to: "Renamed.swift")
        let summary = await worker.waitForHandled(rootID: root.id, throughGeneration: 1)

        XCTAssertEqual(summary?.movedPaths.map(\.fromRelativePath), ["Original.swift"])
        XCTAssertEqual(summary?.movedPaths.map(\.toRelativePath), ["Renamed.swift"])

        let stored = await fixture.sliceCoordinator.loadSlices(forRootPath: root.standardizedFullPath, scope: scope)
        XCTAssertNil(stored["Original.swift"])
        XCTAssertEqual(stored["Renamed.swift"]?.ranges, initialRanges)
    }

    func testHiddenSessionDeleteAndRecreateRemovesThenRebasesSlicesWithNoWindowOpen() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let fileURL = fixture.hiddenRootURL.appendingPathComponent("Target.swift")
        try Data(sampleLines.utf8).write(to: fileURL)

        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        let initialRanges = [LineRange(start: 5, end: 6)]
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: root.standardizedFullPath,
            scope: scope,
            relativePath: "Target.swift",
            content: sampleLines,
            ranges: initialRanges
        )

        try await store.deleteFile(rootID: root.id, relativePath: "Target.swift")
        let deleteSummary = await worker.waitForHandled(rootID: root.id, throughGeneration: 1)
        XCTAssertEqual(deleteSummary?.removedPaths, ["Target.swift"])

        let afterDelete = await fixture.sliceCoordinator.loadSlices(forRootPath: root.standardizedFullPath, scope: scope)
        XCTAssertNil(afterDelete["Target.swift"], "Deleted file slices must be removed from PartitionStore")

        let recreatedText = "inserted 1\ninserted 2\n" + sampleLines
        _ = try await store.createFile(rootID: root.id, relativePath: "Target.swift", content: recreatedText)
        let recreateSummary = await worker.waitForHandled(rootID: root.id, throughGeneration: 2)
        XCTAssertEqual(recreateSummary?.rebasedFiles.map(\.relativePath), ["Target.swift"])

        let afterRecreate = await fixture.sliceCoordinator.loadSlices(forRootPath: root.standardizedFullPath, scope: scope)
        XCTAssertEqual(afterRecreate["Target.swift"]?.ranges, [LineRange(start: 7, end: 8)])
    }

    func testHiddenSessionEditRebasesSlicesAcrossConsecutiveEditsWithNoWindowOpen() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let fileURL = fixture.hiddenRootURL.appendingPathComponent("Edited.swift")
        try Data(sampleLines.utf8).write(to: fileURL)

        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: root.standardizedFullPath,
            scope: scope,
            relativePath: "Edited.swift",
            content: sampleLines,
            ranges: [LineRange(start: 5, end: 6)]
        )

        for added in 1 ... 2 {
            let nextText = String(repeating: "added\n", count: added) + sampleLines
            _ = try await store.editFile(rootID: root.id, relativePath: "Edited.swift", newContent: nextText)
            _ = await worker.waitForHandled(rootID: root.id, throughGeneration: UInt64(added))
            let stored = await fixture.sliceCoordinator.loadSlices(forRootPath: root.standardizedFullPath, scope: scope)
            XCTAssertEqual(stored["Edited.swift"]?.ranges, [LineRange(start: 5 + added, end: 6 + added)])
        }
    }

    func testEventGapResyncsAffectedRootOnlyWithoutTouchingSiblingRoot() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let siblingRootURL = fixture.baseURL.appendingPathComponent("sibling-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingRootURL, withIntermediateDirectories: true)

        try Data(sampleLines.utf8).write(to: fixture.hiddenRootURL.appendingPathComponent("Shifted.swift"))
        try Data(sampleLines.utf8).write(to: fixture.hiddenRootURL.appendingPathComponent("DeletedDuringGap.swift"))
        try Data(sampleLines.utf8).write(to: siblingRootURL.appendingPathComponent("Sibling.swift"))

        let store = WorkspaceFileContextStore()
        // Keep the store's default worker isolated on an unused coordinator so our gap worker owns the test coordinator.
        let unusedHome = fixture.baseURL.appendingPathComponent("unused-home", isDirectory: true)
        try FileManager.default.createDirectory(at: unusedHome, withIntermediateDirectories: true)
        let unusedCoordinator = SelectionSliceCoordinator(store: PartitionStore.makeForTesting(homeDirectory: unusedHome))
        _ = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: unusedCoordinator)

        let affectedRoot = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        let siblingRoot = try await store.loadRoot(path: siblingRootURL.path, kind: .sessionWorktree)
        defer {
            Task {
                await store.unloadRoot(id: affectedRoot.id)
                await store.unloadRoot(id: siblingRoot.id)
            }
        }

        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: affectedRoot.standardizedFullPath,
            scope: scope,
            relativePath: "Shifted.swift",
            content: sampleLines,
            ranges: [LineRange(start: 5, end: 6)]
        )
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: affectedRoot.standardizedFullPath,
            scope: scope,
            relativePath: "DeletedDuringGap.swift",
            content: sampleLines,
            ranges: [LineRange(start: 1, end: 2)]
        )
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: siblingRoot.standardizedFullPath,
            scope: scope,
            relativePath: "Sibling.swift",
            content: sampleLines,
            ranges: [LineRange(start: 3, end: 4)]
        )

        // Mutate the affected root while the gap worker has not yet seen generations 1..2.
        let gapWorker = WorkspaceSliceRebaseWorker(store: store, sliceCoordinator: fixture.sliceCoordinator)
        let shiftedText = "gap 1\ngap 2\n" + sampleLines
        _ = try await store.editFile(rootID: affectedRoot.id, relativePath: "Shifted.swift", newContent: shiftedText)
        try await store.deleteFile(rootID: affectedRoot.id, relativePath: "DeletedDuringGap.swift")

        let affectedLifetime = try await store.rootLifetimeIDForTesting(rootID: affectedRoot.id)
        await store.resetAppliedIndexRecordLookupDiagnosticsForTesting()

        let gapEvent = WorkspaceAppliedIndexBatchEvent(
            rootID: affectedRoot.id,
            rootPath: affectedRoot.standardizedFullPath,
            generation: 2,
            rootLifetimeID: affectedLifetime,
            requiresFullResync: true
        )
        await gapWorker.processAppliedIndexEvent(gapEvent)

        let resyncedRoots = await gapWorker.resyncedRootIDsForTesting()
        XCTAssertEqual(resyncedRoots, [affectedRoot.id], "Event gap must re-read only the affected root")

        let lookupDiagnostics = await store.appliedIndexRecordLookupDiagnosticsForTesting()
        XCTAssertEqual(lookupDiagnostics.rootSnapshots, 1)

        let affectedStored = await fixture.sliceCoordinator.loadSlices(
            forRootPath: affectedRoot.standardizedFullPath,
            scope: scope
        )
        XCTAssertEqual(affectedStored["Shifted.swift"]?.ranges, [LineRange(start: 7, end: 8)])
        XCTAssertNil(affectedStored["DeletedDuringGap.swift"])

        let siblingStored = await fixture.sliceCoordinator.loadSlices(
            forRootPath: siblingRoot.standardizedFullPath,
            scope: scope
        )
        XCTAssertEqual(siblingStored["Sibling.swift"]?.ranges, [LineRange(start: 3, end: 4)])
    }

    func testWorkerLivesAndDiesWithWorkspaceFileContextStore() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        try Data(sampleLines.utf8).write(to: fixture.hiddenRootURL.appendingPathComponent("Teardown.swift"))

        let stopped = DispatchSemaphore(value: 0)
        weak var weakStore: WorkspaceFileContextStore?
        let storeID: ObjectIdentifier
        let worker: WorkspaceSliceRebaseWorker
        let rootID: UUID
        let rootFullPath: String

        do {
            let store = WorkspaceFileContextStore()
            weakStore = store
            storeID = ObjectIdentifier(store)
            worker = await store.configureSliceRebaseWorkerForTesting(
                sliceCoordinator: fixture.sliceCoordinator
            )
            await worker.setDidStopHandlerForTesting {
                stopped.signal()
            }

            let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
            rootID = root.id
            rootFullPath = root.standardizedFullPath
            let registeredWhileAlive = await store.hasRegisteredSliceRebaseWorkerForTesting()
            XCTAssertTrue(registeredWhileAlive)
            let stoppedWhileAlive = await worker.isStoppedForTesting()
            XCTAssertFalse(stoppedWhileAlive)

            await store.unloadRoot(id: root.id)
        }

        let stopResult = await waitOffMain(on: stopped, timeout: .now() + .seconds(5))
        XCTAssertEqual(stopResult, .success, "Worker must stop when WorkspaceFileContextStore tears down")
        XCTAssertNil(weakStore, "Worker must not retain WorkspaceFileContextStore")
        let stoppedAfterTeardown = await worker.isStoppedForTesting()
        XCTAssertTrue(stoppedAfterTeardown)
        XCTAssertFalse(WorkspaceSliceRebaseWorkerRegistry.hasRegisteredWorker(for: storeID))

        // Events delivered after teardown must perform zero work.
        await worker.processAppliedIndexEvent(
            WorkspaceAppliedIndexBatchEvent(
                rootID: rootID,
                rootPath: rootFullPath,
                generation: 99
            )
        )
        let handledAfterStop = await worker.handledGenerationForTesting(rootID: rootID)
        XCTAssertEqual(handledAfterStop, 0)
    }

    @MainActor
    func testSliceRebaseFinishesOffMainWhileMainThreadIsBlocked() async throws {
        XCTAssertTrue(currentThreadIsMain())
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let fileURL = fixture.hiddenRootURL.appendingPathComponent("BlockedMain.swift")
        try Data(sampleLines.utf8).write(to: fileURL)

        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        let scope = PartitionScope(workspaceID: UUID(), tabID: UUID())
        try await seedSlices(
            coordinator: fixture.sliceCoordinator,
            rootPath: root.standardizedFullPath,
            scope: scope,
            relativePath: "BlockedMain.swift",
            content: sampleLines,
            ranges: [LineRange(start: 5, end: 6)]
        )

        let rebaseDone = DispatchSemaphore(value: 0)
        let observedOffMain = OSAllocatedUnfairLock(initialState: false)
        await worker.setDidHandleEventHandlerForTesting { summary in
            guard summary.rootID == root.id, summary.generation >= 1 else { return }
            observedOffMain.withLock { $0 = !currentThreadIsMain() }
            rebaseDone.signal()
        }

        let updatedText = "prepended 1\nprepended 2\n" + sampleLines
        let editTask = Task.detached {
            _ = try await store.editFile(rootID: root.id, relativePath: "BlockedMain.swift", newContent: updatedText)
        }

        // Synchronously block the main thread until the off-main worker finishes rebasing the slice.
        let waitResult = waitSynchronously(on: rebaseDone, timeout: .now() + .seconds(5))
        XCTAssertEqual(
            waitResult,
            .success,
            "WorkspaceSliceRebaseWorker must finish rebasing while the main thread is blocked"
        )

        try await editTask.value
        XCTAssertTrue(observedOffMain.withLock { $0 })

        let stored = await fixture.sliceCoordinator.loadSlices(forRootPath: root.standardizedFullPath, scope: scope)
        XCTAssertEqual(stored["BlockedMain.swift"]?.ranges, [LineRange(start: 7, end: 8)])
    }

    func testReadAfterDiskWritePreservesOriginalForOneRangeMove() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let path = "Ranges.swift"
        try Data(sampleLines.utf8).write(to: fixture.hiddenRootURL.appendingPathComponent(path))
        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        let original = try await store.readContent(rootID: root.id, relativePath: path)
        XCTAssertEqual(original, sampleLines)
        let edited = "added\n" + sampleLines
        let observed = OSAllocatedUnfairLock(initialState: String?.none)
        await store.setStoreEditDeferredPublicationDidRegisterHandlerForTesting { [weak store] rootID, relativePath in
            do {
                let text = try await store?.readContent(rootID: rootID, relativePath: relativePath)
                observed.withLock { $0 = text }
            } catch {
                XCTFail("Read during edit failed: \(error)")
            }
        }
        _ = try await store.editFile(rootID: root.id, relativePath: path, newContent: edited)
        await store.setStoreEditDeferredPublicationDidRegisterHandlerForTesting(nil)
        XCTAssertEqual(observed.withLock { $0 }, edited)

        let fullPath = StandardizedPath.join(standardizedRoot: root.standardizedFullPath, standardizedRelativePath: path)
        let state = await store.sliceRebasePathState(fullPath: fullPath)
        let generation = try XCTUnwrap(state?.appliedIndexGeneration)
        let summaries = await worker.waitForHandledSummaries(rootID: root.id, afterGeneration: 0, throughGeneration: generation)
        let changes = summaries.flatMap(\.rebasedFiles)
        XCTAssertEqual(changes.count, 1)
        let change = try XCTUnwrap(changes.first)
        XCTAssertEqual(change.sourceSnapshot?.text, sampleLines)
        let ranges = await worker.rebaseRangesOffMain(
            oldText: change.sourceSnapshot?.text, newText: change.loadedSnapshot.text, oldRanges: [LineRange(start: 5, end: 6)]
        )
        XCTAssertEqual(ranges, [LineRange(start: 6, end: 7)])
    }

    func testReadContentSeedsBaselineForConsecutiveEditsAndSummaryReplay() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }

        let targetURL = fixture.hiddenRootURL.appendingPathComponent("OpenTab.swift")
        let siblingURL = fixture.hiddenRootURL.appendingPathComponent("Sibling.swift")
        try Data(sampleLines.utf8).write(to: targetURL)
        try Data("sibling\n".utf8).write(to: siblingURL)

        let store = WorkspaceFileContextStore()
        let worker = await store.configureSliceRebaseWorkerForTesting(sliceCoordinator: fixture.sliceCoordinator)
        let root = try await store.loadRoot(path: fixture.hiddenRootURL.path, kind: .sessionWorktree)
        defer { Task { await store.unloadRoot(id: root.id) } }

        // No PartitionStore slices exist on disk; reading through the store seeds the baseline snapshot.
        let initialText = try await store.readContent(rootID: root.id, relativePath: "OpenTab.swift")
        XCTAssertEqual(initialText, sampleLines)

        let firstEdit = "added\n" + sampleLines
        _ = try await store.editFile(rootID: root.id, relativePath: "OpenTab.swift", newContent: firstEdit)
        // An intervening edit on a sibling advances the root generation without hiding the first edit's summary.
        _ = try await store.editFile(rootID: root.id, relativePath: "Sibling.swift", newContent: "sibling updated\n")
        let secondEdit = "added\nadded\n" + sampleLines
        _ = try await store.editFile(rootID: root.id, relativePath: "OpenTab.swift", newContent: secondEdit)

        let fullPath = StandardizedPath.join(
            standardizedRoot: root.standardizedFullPath,
            standardizedRelativePath: "OpenTab.swift"
        )
        let rawState = await store.sliceRebasePathState(fullPath: fullPath)
        let state = try XCTUnwrap(rawState)
        let summaries = await store.waitForSliceRebaseWorkerSummaries(
            rootID: state.rootID,
            rootLifetimeID: state.rootLifetimeID,
            afterGeneration: 0,
            throughGeneration: state.appliedIndexGeneration
        )
        let changes = summaries.flatMap(\.rebasedFiles).filter { $0.fullPath == fullPath }
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes[0].sourceSnapshot?.text, sampleLines)
        XCTAssertEqual(changes[0].loadedSnapshot.text, firstEdit)
        XCTAssertEqual(changes[1].sourceSnapshot?.text, firstEdit)
        XCTAssertEqual(changes[1].loadedSnapshot.text, secondEdit)

        var ranges = [LineRange(start: 5, end: 6)]
        for change in changes {
            let oldText = change.sourceSnapshot?.text ?? change.loadedSnapshot.text
            ranges = await worker.rebaseRangesOffMain(
                oldText: oldText,
                newText: change.loadedSnapshot.text,
                oldRanges: ranges
            )
        }
        XCTAssertEqual(ranges, [LineRange(start: 7, end: 8)])
    }

    // MARK: - Helpers

    private struct Fixture {
        let baseURL: URL
        let hiddenRootURL: URL
        let sliceCoordinator: SelectionSliceCoordinator

        func cleanup() {
            try? FileManager.default.removeItem(at: baseURL)
        }
    }

    private func makeFixture() throws -> Fixture {
        let baseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkspaceSliceRebaseWorkerTests-\(UUID().uuidString)", isDirectory: true)
        let hiddenRootURL = baseURL.appendingPathComponent("hidden-worktree", isDirectory: true)
        let homeURL = baseURL.appendingPathComponent("profile-home", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenRootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        let partitionStore = PartitionStore.makeForTesting(homeDirectory: homeURL)
        return Fixture(
            baseURL: baseURL,
            hiddenRootURL: hiddenRootURL,
            sliceCoordinator: SelectionSliceCoordinator(store: partitionStore)
        )
    }

    private func seedSlices(
        coordinator: SelectionSliceCoordinator,
        rootPath: String,
        scope: PartitionScope,
        relativePath: String,
        content: String,
        ranges: [LineRange]
    ) async throws {
        let anchors = SliceRebaseEngine.buildAnchors(content: content, ranges: ranges)
        _ = try await coordinator.applyPartitionUpdates(
            forRootPath: rootPath,
            scope: scope,
            updates: [
                StandardizedPath.relative(relativePath): PartitionStore.SliceUpdate(
                    ranges: ranges,
                    fileModificationTime: nil,
                    anchors: anchors
                )
            ],
            mode: .setPaths
        )
    }
}

private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
}

private func waitSynchronously(
    on semaphore: DispatchSemaphore,
    timeout: DispatchTime
) -> DispatchTimeoutResult {
    semaphore.wait(timeout: timeout)
}

private func waitOffMain(
    on semaphore: DispatchSemaphore,
    timeout: DispatchTime
) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: semaphore.wait(timeout: timeout))
        }
    }
}
