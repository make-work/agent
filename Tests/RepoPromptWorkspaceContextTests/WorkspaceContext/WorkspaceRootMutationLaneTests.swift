import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
@testable import RepoPromptWorkspaceContext
import XCTest

#if DEBUG
    /// Catalog changes that cover a whole root run one at a time, after every running file write in
    /// that root. File writes never wait for them.
    final class WorkspaceRootMutationLaneTests: XCTestCase {
        func testRootMutationsOnOneRootRunOneAtATime() async throws {
            let store = WorkspaceFileContextStore()
            let rootID = try await loadRoot(in: store, name: "Serial").id
            let first = Gate()
            let second = Gate()
            let firstRun = Task { await store.withRootMutationTokenForTesting(rootID: rootID) { await first.pass() } }
            try await waitUntil("first holds the root") { await first.wasReached }
            let secondRun = Task { await store.withRootMutationTokenForTesting(rootID: rootID) { await second.pass() } }
            try await waitUntil("second waits") { await store.rootMutationWaiterCountForTesting(rootID: rootID) == 1 }
            let startedEarly = await second.wasReached
            XCTAssertFalse(startedEarly)

            await first.open()
            try await waitUntil("second holds the root") { await second.wasReached }
            await second.open()
            let results = await [firstRun.value, secondRun.value]
            XCTAssertEqual(results, [true, true])
            let isHeld = await store.rootMutationTokenIsHeldForTesting(rootID: rootID)
            XCTAssertFalse(isHeld)
        }

        func testRootMutationWaitsForARunningFileWrite() async throws {
            let store = WorkspaceFileContextStore()
            let rootID = try await loadRoot(in: store, name: "WaitsForWrite").id
            let write = Gate()
            await store.setCreateFilePostDiskWriteHandlerForTesting { _, _ in await write.pass() }
            let creation = Task { try await store.createFile(rootID: rootID, relativePath: "new.txt", content: "new") }
            try await waitUntil("the write is running") { await write.wasReached }

            let catalogedWhenGranted = Recorder<Bool>()
            let mutation = Task {
                await store.withRootMutationTokenForTesting(rootID: rootID) {
                    await catalogedWhenGranted.record(store.file(rootID: rootID, relativePath: "new.txt") != nil)
                }
            }
            try await waitUntil("the root mutation waits") {
                await store.rootMutationWaiterCountForTesting(rootID: rootID) == 1
            }
            await write.open()
            _ = try await creation.value
            let granted = await mutation.value
            XCTAssertTrue(granted)
            let observed = await catalogedWhenGranted.values
            XCTAssertEqual(observed, [true])
        }

        /// A file write that waited here would deadlock with a root mutation waiting for that write.
        func testFileWriteDoesNotWaitForARootMutation() async throws {
            let store = WorkspaceFileContextStore()
            let rootID = try await loadRoot(in: store, name: "WriteProceeds").id
            let hold = Gate()
            let mutation = Task { await store.withRootMutationTokenForTesting(rootID: rootID) { await hold.pass() } }
            try await waitUntil("the root is held") { await hold.wasReached }

            let finished = Recorder<Bool>()
            let creation = Task {
                _ = try await store.createFile(rootID: rootID, relativePath: "new.txt", content: "new")
                await finished.record(true)
            }
            try await waitUntil("the write finishes") { await finished.values == [true] }
            let isStillHeld = await store.rootMutationTokenIsHeldForTesting(rootID: rootID)
            XCTAssertTrue(isStillHeld)
            await hold.open()
            try await creation.value
            _ = await mutation.value
        }

        func testMissingFileIsPrunedInsideARootMutation() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await loadRoot(in: store, name: "PruneInside", files: ["gone.txt"])
            try FileManager.default.removeItem(atPath: root.standardizedFullPath + "/gone.txt")
            let outcome = Recorder<Bool>()
            let mutation = Task {
                await store.withRootMutationTokenForTesting(rootID: root.id) {
                    let pruned = try? await store.fenceAndPruneCatalogFileMissingOnDisk(
                        rootID: root.id, relativePath: "gone.txt", publishDelta: false
                    )
                    await outcome.record(pruned == true)
                }
            }
            try await waitUntil("the prune finishes") { await outcome.values == [true] }
            _ = await mutation.value
            let file = await store.file(rootID: root.id, relativePath: "gone.txt")
            XCTAssertNil(file)
        }

        func testCancelledPruneThrowsAndKeepsTheCatalogEntry() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await loadRoot(in: store, name: "PruneCancelled", files: ["gone.txt"])
            try FileManager.default.removeItem(atPath: root.standardizedFullPath + "/gone.txt")
            let start = Gate()
            let prune = Task {
                await start.pass()
                return try await store.fenceAndPruneCatalogFileMissingOnDisk(
                    rootID: root.id, relativePath: "gone.txt", publishDelta: false
                )
            }
            prune.cancel()
            await start.open()
            do {
                _ = try await prune.value
                XCTFail("A cancelled prune must not report a result")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            let file = await store.file(rootID: root.id, relativePath: "gone.txt")
            XCTAssertNotNil(file)
            let tokens = await store.pathMutationTokenCountForTesting(rootID: root.id, relativePath: "gone.txt")
            XCTAssertEqual(tokens, 0)
        }

        func testCancelledRootMutationLeavesTheQueue() async throws {
            let store = WorkspaceFileContextStore()
            let rootID = try await loadRoot(in: store, name: "CancelledWaiter").id
            let hold = Gate()
            let holder = Task { await store.withRootMutationTokenForTesting(rootID: rootID) { await hold.pass() } }
            try await waitUntil("the root is held") { await hold.wasReached }
            let waiter = Task { await store.withRootMutationTokenForTesting(rootID: rootID) {} }
            try await waitUntil("the waiter queues") { await store.rootMutationWaiterCountForTesting(rootID: rootID) == 1 }
            waiter.cancel()
            let wasGranted = await waiter.value
            XCTAssertFalse(wasGranted)
            let waiters = await store.rootMutationWaiterCountForTesting(rootID: rootID)
            XCTAssertEqual(waiters, 0)
            await hold.open()
            _ = await holder.value
            let nextIsGranted = await store.withRootMutationTokenForTesting(rootID: rootID) {}
            XCTAssertTrue(nextIsGranted)
        }

        func testCancelledRepositoryBatchWaitsItsTurnAndKeepsAFileThatExists() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await loadRoot(in: store, name: "CancelledBatch", files: ["gone.txt", "back.txt"])
            try FileManager.default.removeItem(atPath: root.standardizedFullPath + "/gone.txt")
            let hold = Gate()
            let holder = Task { await store.withRootMutationTokenForTesting(rootID: root.id) { await hold.pass() } }
            try await waitUntil("the root is held") { await hold.wasReached }

            let start = Gate()
            let batch = Task {
                await start.pass()
                await store.replayObservedFileSystemDeltas(
                    rootID: root.id,
                    deltas: [.folderRemoved(".git"), .fileRemoved("gone.txt"), .fileRemoved("back.txt")]
                )
            }
            batch.cancel()
            await start.open()
            try await waitUntil("the cancelled batch queues") {
                await store.rootMutationWaiterCountForTesting(rootID: root.id) == 1
            }
            let whileHeld = await store.file(rootID: root.id, relativePath: "gone.txt")
            XCTAssertNotNil(whileHeld)

            await hold.open()
            _ = await holder.value
            await batch.value
            let gone = await store.file(rootID: root.id, relativePath: "gone.txt")
            XCTAssertNil(gone)
            let back = await store.file(rootID: root.id, relativePath: "back.txt")
            XCTAssertNotNil(back)
        }

        func testTrashingAnEmptyFolderHoldsItsPath() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await loadRoot(in: store, name: "TrashEmptyFolder", folders: ["empty"])
            let folder = await store.folder(rootID: root.id, relativePath: "empty")
            XCTAssertNotNil(folder)
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let release = DispatchSemaphore(value: 0)
            await service.setMoveItemToTrashIOForTesting { url in
                release.wait()
                try FileManager.default.removeItem(at: url)
                return nil
            }
            let trash = Task { try await store.moveItemToTrash(rootID: root.id, relativePath: "empty") }
            do {
                try await waitUntil("the folder path is held") {
                    await store.pathMutationTokenCountForTesting(rootID: root.id, relativePath: "empty") == 1
                }
            } catch {
                release.signal()
                throw error
            }
            release.signal()
            try await trash.value
            let remaining = await store.pathMutationTokenCountForTesting(rootID: root.id, relativePath: "empty")
            XCTAssertEqual(remaining, 0)
        }

        func testCancelledFileWriteKeepsRootMutationsOutUntilItsBytesLand() async throws {
            let store = WorkspaceFileContextStore()
            let root = try await loadRoot(in: store, name: "CancelledWrite")
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let write = Gate()
            await service.setCreateFileDataPreparationForTesting { content in
                await write.pass()
                return Data(content.utf8)
            }
            let creation = Task { try await store.createFile(rootID: root.id, relativePath: "late.txt", content: "late") }
            try await waitUntil("the write is running") { await write.wasReached }
            creation.cancel()
            guard case .failure = await creation.result else { return XCTFail("The cancelled create must fail") }

            let path = root.standardizedFullPath + "/late.txt"
            let writtenWhenGranted = Recorder<Bool>()
            let mutation = Task {
                await store.withRootMutationTokenForTesting(rootID: root.id) {
                    await writtenWhenGranted.record(FileManager.default.fileExists(atPath: path))
                }
            }
            try await waitUntil("the root mutation waits") {
                await store.rootMutationWaiterCountForTesting(rootID: root.id) == 1
            }
            await write.open()
            let granted = await mutation.value
            XCTAssertTrue(granted)
            let observed = await writtenWhenGranted.values
            XCTAssertEqual(observed, [true])
            let tokens = await store.pathMutationTokenCountForTesting(rootID: root.id, relativePath: "late.txt")
            XCTAssertEqual(tokens, 0)
        }

        func testRefusedCommitWakesCancelledEditWaitingOnTheSameFile() async throws {
            struct Refused: Error {}
            let store = WorkspaceFileContextStore()
            let path = "draft.txt"
            let root = try await loadRoot(in: store, name: "RefusedEdit", files: [path])
            let loadedService = await store.fileSystemServiceForTesting(rootID: root.id)
            let service = try XCTUnwrap(loadedService)
            let approval = Gate()
            addTeardownBlock { await approval.open() }
            let controller = DomainMutationCommitController(willCommit: {
                await approval.pass()
                throw Refused()
            })
            let first = Task {
                try await MCPDomainMutationCommitContext.controllerTaskLocal.withValue(controller) {
                    _ = try await store.editFile(rootID: root.id, relativePath: path, newContent: "refused")
                }
            }
            try await waitUntil("first edit holds the path") { await approval.wasReached }

            let start = Gate()
            let second = Task {
                await start.pass()
                _ = try await store.editFile(rootID: root.id, relativePath: path, newContent: "cancelled")
            }
            second.cancel()
            await start.open()
            do {
                try await second.value
                XCTFail("The second edit should be cancelled")
            } catch is CancellationError {}
            try await waitUntil("cancelled edit waits for the path") {
                await service.pendingMutationDrainWaiterCountForTesting() == 1
            }

            await approval.open()
            do {
                try await first.value
                XCTFail("The first edit should be refused")
            } catch is Refused {}
            // A later write would wake a stranded waiter and hide the missed notification.
            let waiting = await service.pendingMutationDrainWaiterCountForTesting()
            XCTAssertEqual(waiting, 0)
            try await waitUntil("cancelled edit releases its path token") {
                await store.pathMutationTokenCountForTesting(rootID: root.id, relativePath: path) == 0
            }
            _ = try await store.editFile(rootID: root.id, relativePath: path, newContent: "third", expectedOriginalContent: "content")
            let saved = try await store.readContent(rootID: root.id, relativePath: path)
            XCTAssertEqual(saved, "third")
        }

        func testRootsDoNotBlockEachOther() async throws {
            let store = WorkspaceFileContextStore()
            let heldID = try await loadRoot(in: store, name: "Held").id
            let otherID = try await loadRoot(in: store, name: "Other").id
            let hold = Gate()
            let holder = Task { await store.withRootMutationTokenForTesting(rootID: heldID) { await hold.pass() } }
            try await waitUntil("the first root is held") { await hold.wasReached }
            let finished = Recorder<Bool>()
            let other = Task {
                await finished.record(store.withRootMutationTokenForTesting(rootID: otherID) {})
            }
            try await waitUntil("the other root proceeds") { await finished.values == [true] }
            await hold.open()
            _ = await holder.value
            await other.value
        }

        func testUnloadingARootReleasesItsWaiters() async throws {
            let store = WorkspaceFileContextStore()
            let rootID = try await loadRoot(in: store, name: "Unloaded").id
            let hold = Gate()
            let holder = Task { await store.withRootMutationTokenForTesting(rootID: rootID) { await hold.pass() } }
            try await waitUntil("the root is held") { await hold.wasReached }
            let finished = Recorder<Bool>()
            let waiter = Task {
                await finished.record(store.withRootMutationTokenForTesting(rootID: rootID) {})
            }
            try await waitUntil("the waiter queues") { await store.rootMutationWaiterCountForTesting(rootID: rootID) == 1 }
            await store.unloadRoot(id: rootID)
            try await waitUntil("the waiter leaves") { await finished.values == [false] }
            await hold.open()
            _ = await holder.value
            await waiter.value
        }

        // MARK: - Support

        private func loadRoot(
            in store: WorkspaceFileContextStore,
            name: String,
            files: [String] = [],
            folders: [String] = []
        ) async throws -> WorkspaceRootRecord {
            let url = try makeTestDirectory(name: name)
            for folder in folders {
                try FileManager.default.createDirectory(at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            for file in files {
                try "content".write(to: url.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            let root = try await store.loadRoot(path: url.path)
            addTeardownBlock { await store.unloadRoot(id: root.id) }
            return root
        }

        private func waitUntil(_ description: String, _ condition: () async -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while await !condition() {
                guard ContinuousClock.now < deadline else { throw WaitTimeout(description: description) }
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        private struct WaitTimeout: Error {
            let description: String
        }

        private actor Gate {
            private(set) var wasReached = false
            private var isOpen = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func pass() async {
                wasReached = true
                guard !isOpen else { return }
                await withCheckedContinuation { waiters.append($0) }
            }

            func open() {
                isOpen = true
                waiters.forEach { $0.resume() }
                waiters.removeAll()
            }
        }

        private actor Recorder<Value: Sendable> {
            private(set) var values: [Value] = []

            func record(_ value: Value) {
                values.append(value)
            }
        }
    }
#endif
