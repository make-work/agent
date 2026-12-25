import Foundation
import os
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptWorkspaceCore

/// Snapshot of file text and modification time used as the base or target of a slice rebase.
package struct WorkspaceSliceRebaseSourceSnapshotPayload: Equatable, Sendable {
    package let text: String
    package let modificationTime: Double

    package init(text: String, modificationTime: Double) {
        self.text = text
        self.modificationTime = modificationTime
    }
}

/// Describes one file rename whose slices were migrated by `WorkspaceSliceRebaseWorker`.
package struct WorkspaceSliceRebasePathMove: Equatable, Sendable {
    package let fromRelativePath: String
    package let toRelativePath: String
    package let fromFullPath: String
    package let toFullPath: String
}

/// Describes one modified file processed off-main by `WorkspaceSliceRebaseWorker`.
package struct WorkspaceSliceRebaseFileChange: Equatable, Sendable {
    package let rootID: UUID
    package let rootLifetimeID: UUID?
    package let rootPath: String
    package let fileID: UUID
    package let relativePath: String
    package let fullPath: String
    package let sourceSnapshot: WorkspaceSliceRebaseSourceSnapshotPayload?
    package let loadedSnapshot: WorkspaceSliceRebaseSourceSnapshotPayload
}

/// Summary of one `WorkspaceAppliedIndexBatchEvent` processed off-main by `WorkspaceSliceRebaseWorker`.
package struct WorkspaceSliceRebaseBatchSummary: Equatable, Sendable {
    package let rootID: UUID
    package let rootLifetimeID: UUID?
    package let generation: UInt64
    package let didFullRootResync: Bool
    package let movedPaths: [WorkspaceSliceRebasePathMove]
    package let removedPaths: [String]
    package let rebasedFiles: [WorkspaceSliceRebaseFileChange]
}

/// Registry binding at most one `WorkspaceSliceRebaseWorker` to each live `WorkspaceFileContextStore`.
///
/// Entries are removed automatically when the store deallocates and finishes its applied-index stream,
/// ensuring the worker lives and dies with its owning store without introducing a retain cycle.
enum WorkspaceSliceRebaseWorkerRegistry {
    private struct Slot {
        let workerID: UUID
        let worker: WorkspaceSliceRebaseWorker
    }

    private static let slots = OSAllocatedUnfairLock<[ObjectIdentifier: Slot]>(initialState: [:])

    static func existingWorker(for storeID: ObjectIdentifier) -> WorkspaceSliceRebaseWorker? {
        slots.withLock { $0[storeID]?.worker }
    }

    static func installIfAbsent(
        storeID: ObjectIdentifier,
        make: () -> WorkspaceSliceRebaseWorker
    ) -> (worker: WorkspaceSliceRebaseWorker, workerID: UUID, didInstall: Bool) {
        slots.withLock { table in
            if let existing = table[storeID] {
                return (existing.worker, existing.workerID, false)
            }
            let workerID = UUID()
            let worker = make()
            table[storeID] = Slot(workerID: workerID, worker: worker)
            return (worker, workerID, true)
        }
    }

    static func replace(
        storeID: ObjectIdentifier,
        worker: WorkspaceSliceRebaseWorker
    ) -> (previous: WorkspaceSliceRebaseWorker?, workerID: UUID) {
        slots.withLock { table in
            let previous = table[storeID]?.worker
            let workerID = UUID()
            table[storeID] = Slot(workerID: workerID, worker: worker)
            return (previous, workerID)
        }
    }

    static func remove(storeID: ObjectIdentifier, workerID: UUID) {
        slots.withLock { table in
            if table[storeID]?.workerID == workerID {
                table.removeValue(forKey: storeID)
            }
        }
    }

    #if DEBUG
        static func hasRegisteredWorker(for storeID: ObjectIdentifier) -> Bool {
            slots.withLock { $0[storeID] != nil }
        }
    #endif
}

/// Off-main per-store worker that maintains persisted selection slices across file modifications,
/// renames, deletes, recreates, and event gaps — including hidden worktrees and workspaces with no open window.
package actor WorkspaceSliceRebaseWorker {
    private static let sliceTimestampTolerance: TimeInterval = 0.001
    private static let maxDeletedTombstones = 64
    private static let maxCachedSummariesPerRoot = 16

    private struct RootLifetimeKey: Hashable {
        let rootID: UUID
        let rootLifetimeID: UUID?
    }

    private struct CachedSourceSnapshot {
        let rootID: UUID
        let rootLifetimeID: UUID?
        let payload: WorkspaceSliceRebaseSourceSnapshotPayload
    }

    private struct DeletedSliceTombstone {
        let rootID: UUID
        let rootLifetimeID: UUID?
        let rootPath: String
        let relativePath: String
        let entries: [(scope: PartitionScope, stored: PartitionStore.StoredSlices)]
        let sourceSnapshot: WorkspaceSliceRebaseSourceSnapshotPayload?
        let ordinal: UInt64
    }

    private struct GenerationWaiter {
        let id: UUID
        let rootID: UUID
        let rootLifetimeID: UUID?
        let targetGeneration: UInt64
        let continuation: CheckedContinuation<WorkspaceSliceRebaseBatchSummary?, Never>
    }

    private weak var store: WorkspaceFileContextStore?
    private let sliceCoordinator: SelectionSliceCoordinator
    private var eventLoopTask: Task<Void, Never>?
    private var isStopped = false

    private var handledGenerationByRootLifetime: [RootLifetimeKey: UInt64] = [:]
    private var latestHandledGenerationByRootID: [UUID: UInt64] = [:]
    private var recentSummariesByRootID: [UUID: [WorkspaceSliceRebaseBatchSummary]] = [:]
    private var sourceSnapshotsByFullPath: [String: CachedSourceSnapshot] = [:]
    private var deletedTombstonesByKey: [String: DeletedSliceTombstone] = [:]
    private var nextTombstoneOrdinal: UInt64 = 0
    private var waiters: [UUID: GenerationWaiter] = [:]

    #if DEBUG
        private var willProcessEventHandler: (@Sendable (WorkspaceAppliedIndexBatchEvent) async -> Void)?
        private var didHandleEventHandler: (@Sendable (WorkspaceSliceRebaseBatchSummary) async -> Void)?
        private var didStopHandler: (@Sendable () -> Void)?
        private var resyncedRootIDs: [UUID] = []
    #endif

    package init(
        store: WorkspaceFileContextStore,
        sliceCoordinator: SelectionSliceCoordinator = SelectionSliceCoordinator()
    ) {
        self.store = store
        self.sliceCoordinator = sliceCoordinator
    }

    func start(stream: AsyncStream<WorkspaceAppliedIndexBatchEvent>) {
        guard !isStopped, eventLoopTask == nil else { return }
        eventLoopTask = Task(priority: .utility) { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { break }
                await processAppliedIndexEvent(event)
            }
            await self?.stop()
        }
    }

    package func stop() {
        guard !isStopped else { return }
        isStopped = true
        eventLoopTask?.cancel()
        eventLoopTask = nil
        handledGenerationByRootLifetime.removeAll()
        latestHandledGenerationByRootID.removeAll()
        recentSummariesByRootID.removeAll()
        sourceSnapshotsByFullPath.removeAll()
        deletedTombstonesByKey.removeAll()
        let pendingWaiters = Array(waiters.values)
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.continuation.resume(returning: nil)
        }
        #if DEBUG
            didStopHandler?()
        #endif
    }

    /// Waits off-main until the worker has processed `throughGeneration` for `rootID`
    /// (or until the root unloads or the worker stops).
    package func waitForHandled(
        rootID: UUID,
        rootLifetimeID: UUID? = nil,
        throughGeneration targetGeneration: UInt64
    ) async -> WorkspaceSliceRebaseBatchSummary? {
        guard !isStopped, targetGeneration > 0 else { return nil }
        if isSatisfied(rootID: rootID, rootLifetimeID: rootLifetimeID, targetGeneration: targetGeneration) {
            return latestSummary(forRootID: rootID, generation: targetGeneration)
        }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            if isStopped {
                continuation.resume(returning: nil)
                return
            }
            if isSatisfied(rootID: rootID, rootLifetimeID: rootLifetimeID, targetGeneration: targetGeneration) {
                continuation.resume(returning: latestSummary(forRootID: rootID, generation: targetGeneration))
                return
            }
            waiters[waiterID] = GenerationWaiter(
                id: waiterID,
                rootID: rootID,
                rootLifetimeID: rootLifetimeID,
                targetGeneration: targetGeneration,
                continuation: continuation
            )
        }
    }

    /// Waits off-main until `throughGeneration` is handled, returning all cached summaries
    /// in `(afterGeneration ... throughGeneration]` in generation order.
    package func waitForHandledSummaries(
        rootID: UUID,
        rootLifetimeID: UUID? = nil,
        afterGeneration: UInt64,
        throughGeneration targetGeneration: UInt64
    ) async -> [WorkspaceSliceRebaseBatchSummary] {
        guard !isStopped, targetGeneration > 0 else { return [] }
        _ = await waitForHandled(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            throughGeneration: targetGeneration
        )
        guard let history = recentSummariesByRootID[rootID] else { return [] }
        return history.filter { summary in
            guard summary.generation > afterGeneration, summary.generation <= targetGeneration else {
                return false
            }
            if let rootLifetimeID, let summaryLifetime = summary.rootLifetimeID, summaryLifetime != rootLifetimeID {
                return false
            }
            return true
        }
    }

    /// Runs pure `SliceRebaseEngine` range rebasing off-main for callers updating in-memory tab slices.
    package func rebaseRangesOffMain(
        oldText: String?,
        newText: String,
        oldRanges: [LineRange],
        anchors: [SliceAnchor]? = nil
    ) -> [LineRange] {
        let result = SliceRebaseEngine.rebase(
            oldText: oldText,
            newText: newText,
            oldRanges: oldRanges,
            anchors: anchors
        )
        return result.isStale ? oldRanges : SliceRangeMath.normalize(result.rebased)
    }

    /// Processes a single applied-index batch off-main. Exposed to `package` for deterministic unit tests.
    package func processAppliedIndexEvent(_ event: WorkspaceAppliedIndexBatchEvent) async {
        guard !isStopped, !Task.isCancelled, let store else { return }
        #if DEBUG
            if let willProcessEventHandler {
                await willProcessEventHandler(event)
            }
        #endif
        guard !isStopped, !Task.isCancelled else { return }

        let rootPath = StandardizedPath.absolute(event.rootPath)
        let lifetimeKey = RootLifetimeKey(rootID: event.rootID, rootLifetimeID: event.rootLifetimeID)

        if event.isRootUnload {
            clearState(forRootID: event.rootID, rootLifetimeID: event.rootLifetimeID)
            let summary = WorkspaceSliceRebaseBatchSummary(
                rootID: event.rootID,
                rootLifetimeID: event.rootLifetimeID,
                generation: event.generation,
                didFullRootResync: false,
                movedPaths: [],
                removedPaths: [],
                rebasedFiles: []
            )
            resumeWaitersForRootUnload(rootID: event.rootID, rootLifetimeID: event.rootLifetimeID, summary: summary)
            #if DEBUG
                if let didHandleEventHandler {
                    await didHandleEventHandler(summary)
                }
            #endif
            return
        }

        let handled = handledGenerationByRootLifetime[lifetimeKey] ?? 0
        guard event.generation > handled else { return }

        seedSourceSnapshots(from: event)

        let expectedGeneration = handled &+ 1
        if event.requiresFullResync || event.generation != expectedGeneration {
            let summary = await resyncAffectedRoot(event: event, rootPath: rootPath, store: store)
            recordHandled(summary: summary, lifetimeKey: lifetimeKey)
            #if DEBUG
                if let didHandleEventHandler {
                    await didHandleEventHandler(summary)
                }
            #endif
            return
        }

        let removedRelPaths = Set(
            event.removedFilePaths
                .map(StandardizedPath.relative)
                .filter { !$0.isEmpty }
        )
        var upsertedByRelPath: [String: WorkspaceFileRecord] = [:]
        upsertedByRelPath.reserveCapacity(event.upsertedFiles.count)
        for file in event.upsertedFiles where file.rootID == event.rootID {
            upsertedByRelPath[file.standardizedRelativePath] = file
        }

        if removedRelPaths.isEmpty, upsertedByRelPath.isEmpty, event.modifiedFileIDs.isEmpty {
            let summary = WorkspaceSliceRebaseBatchSummary(
                rootID: event.rootID,
                rootLifetimeID: event.rootLifetimeID,
                generation: event.generation,
                didFullRootResync: false,
                movedPaths: [],
                removedPaths: [],
                rebasedFiles: []
            )
            recordHandled(summary: summary, lifetimeKey: lifetimeKey)
            #if DEBUG
                if let didHandleEventHandler {
                    await didHandleEventHandler(summary)
                }
            #endif
            return
        }

        let scopes = await sliceCoordinator.listScopes(forRootPath: rootPath)
        var movedPaths: [WorkspaceSliceRebasePathMove] = []
        var removedPaths: [String] = []
        var rebasedFiles: [WorkspaceSliceRebaseFileChange] = []

        // 1. Paths present in both removed and upserted in the same batch represent atomic recreate/replace.
        let sameBatchRecreatedPaths = removedRelPaths.intersection(upsertedByRelPath.keys)
        var pureRemovedPaths = removedRelPaths.subtracting(sameBatchRecreatedPaths)
        var pureUpsertedByRelPath = upsertedByRelPath.filter { !sameBatchRecreatedPaths.contains($0.key) }

        // 2. Detect file renames within the batch (deterministic 1-to-1 rename, or anchor-matched unique pair).
        if !pureRemovedPaths.isEmpty, !pureUpsertedByRelPath.isEmpty {
            let renamePairs = await resolveRenamePairs(
                removedRelPaths: pureRemovedPaths,
                upsertedByRelPath: pureUpsertedByRelPath,
                rootID: event.rootID,
                rootPath: rootPath,
                scopes: scopes,
                store: store
            )
            for (oldRel, newFile) in renamePairs {
                pureRemovedPaths.remove(oldRel)
                pureUpsertedByRelPath.removeValue(forKey: newFile.standardizedRelativePath)
                await migrateRenamedFileSlices(
                    oldRel: oldRel,
                    newFile: newFile,
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    rootPath: rootPath,
                    scopes: scopes,
                    store: store
                )
                let oldFullPath = StandardizedPath.join(standardizedRoot: rootPath, standardizedRelativePath: oldRel)
                movedPaths.append(WorkspaceSliceRebasePathMove(
                    fromRelativePath: oldRel,
                    toRelativePath: newFile.standardizedRelativePath,
                    fromFullPath: oldFullPath,
                    toFullPath: newFile.standardizedFullPath
                ))
            }
        }

        // 3. Handle pure deletions: remove slices from PartitionStore and keep a bounded tombstone
        //    so a subsequent recreate at the same path can restore & rebase them.
        if !pureRemovedPaths.isEmpty {
            for relPath in pureRemovedPaths.sorted() {
                let didRemove = await handleDeletedFileSlices(
                    relativePath: relPath,
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    rootPath: rootPath,
                    scopes: scopes
                )
                if didRemove {
                    removedPaths.append(relPath)
                }
            }
        }

        // 4. Handle same-batch recreates and post-delete recreates (upserted paths matching existing slices or tombstones).
        let recreateCandidates: [WorkspaceFileRecord] =
            sameBatchRecreatedPaths.sorted().compactMap { upsertedByRelPath[$0] }
                + pureUpsertedByRelPath.keys.sorted().compactMap { pureUpsertedByRelPath[$0] }
        for file in recreateCandidates {
            if let change = await handleRecreatedOrUpsertedFileSlices(
                file: file,
                rootID: event.rootID,
                rootLifetimeID: event.rootLifetimeID,
                rootPath: rootPath,
                scopes: scopes,
                store: store
            ) {
                rebasedFiles.append(change)
            }
        }

        // 5. Handle in-place modified files via targeted lookup (never enumerating the whole root).
        if !event.modifiedFileIDs.isEmpty,
           let lookup = await store.appliedIndexRecordLookup(
               rootID: event.rootID,
               fileIDs: event.modifiedFileIDs,
               folderIDs: []
           ),
           lookup.root.id == event.rootID,
           lookup.root.standardizedFullPath == rootPath
        {
            for fileID in event.modifiedFileIDs {
                guard let file = lookup.filesByID[fileID] else { continue }
                if let rootLifetimeID = event.rootLifetimeID {
                    guard await store.sliceRebaseFileIsCurrent(
                        rootID: event.rootID,
                        rootLifetimeID: rootLifetimeID,
                        fileID: fileID,
                        relativePath: file.standardizedRelativePath,
                        fullPath: file.standardizedFullPath
                    ) else { continue }
                }
                if let change = await handleModifiedFileSlices(
                    file: file,
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    rootPath: rootPath,
                    scopes: scopes,
                    store: store
                ) {
                    rebasedFiles.append(change)
                }
            }
        }

        let summary = WorkspaceSliceRebaseBatchSummary(
            rootID: event.rootID,
            rootLifetimeID: event.rootLifetimeID,
            generation: event.generation,
            didFullRootResync: false,
            movedPaths: movedPaths,
            removedPaths: removedPaths,
            rebasedFiles: rebasedFiles
        )
        recordHandled(summary: summary, lifetimeKey: lifetimeKey)
        #if DEBUG
            if let didHandleEventHandler {
                await didHandleEventHandler(summary)
            }
        #endif
    }

    // MARK: - Event-Gap Single-Root Resync

    private func resyncAffectedRoot(
        event: WorkspaceAppliedIndexBatchEvent,
        rootPath: String,
        store: WorkspaceFileContextStore
    ) async -> WorkspaceSliceRebaseBatchSummary {
        #if DEBUG
            resyncedRootIDs.append(event.rootID)
        #endif
        guard let snapshot = await store.appliedIndexRootSnapshot(rootID: event.rootID),
              snapshot.root.id == event.rootID,
              snapshot.root.standardizedFullPath == rootPath
        else {
            return WorkspaceSliceRebaseBatchSummary(
                rootID: event.rootID,
                rootLifetimeID: event.rootLifetimeID,
                generation: event.generation,
                didFullRootResync: true,
                movedPaths: [],
                removedPaths: [],
                rebasedFiles: []
            )
        }

        let liveFilesByRelPath: [String: WorkspaceFileRecord] = Dictionary(
            uniqueKeysWithValues: snapshot.files.map { ($0.standardizedRelativePath, $0) }
        )
        let scopes = await sliceCoordinator.listScopes(forRootPath: rootPath)
        var removedPaths = Set<String>()
        var rebasedByFileID: [UUID: WorkspaceSliceRebaseFileChange] = [:]

        for scope in scopes {
            let storedByRelPath = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            for (relPath, stored) in storedByRelPath where !stored.ranges.isEmpty {
                let normalizedRel = StandardizedPath.relative(relPath)
                guard let liveFile = liveFilesByRelPath[normalizedRel] else {
                    // File no longer exists in the affected root after the gap.
                    _ = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                        forRootPath: rootPath,
                        scope: scope,
                        updates: [
                            normalizedRel: PartitionStore.SliceUpdate(
                                ranges: [],
                                fileModificationTime: stored.fileModificationTime,
                                anchors: []
                            )
                        ],
                        mode: .setPaths,
                        expectedCurrent: [normalizedRel: stored]
                    )
                    removedPaths.insert(normalizedRel)
                    continue
                }

                let liveModTime = liveFile.modificationDate?.timeIntervalSince1970
                let timestampChanged: Bool = if let storedTime = stored.fileModificationTime, let liveModTime {
                    abs(storedTime - liveModTime) > Self.sliceTimestampTolerance
                } else {
                    true
                }
                guard timestampChanged else { continue }
                guard let loaded = await loadValidatedSnapshot(
                    store: store,
                    rootID: event.rootID,
                    relativePath: normalizedRel
                ) else { continue }

                let cachedSource = sourceSnapshotsByFullPath[liveFile.standardizedFullPath]?.payload
                let oldText = resolveOldText(sourceSnapshot: cachedSource, stored: stored)
                let rebased = rebaseAndBuildAnchors(
                    oldText: oldText,
                    newText: loaded.text,
                    stored: stored
                )
                guard !rebased.isStale else { continue }
                if rebased.ranges != stored.ranges
                    || rebased.anchors != stored.anchors
                    || stored.fileModificationTime.map({ abs($0 - loaded.modificationTime) > Self.sliceTimestampTolerance }) ?? true
                {
                    _ = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                        forRootPath: rootPath,
                        scope: scope,
                        updates: [
                            normalizedRel: PartitionStore.SliceUpdate(
                                ranges: rebased.ranges,
                                fileModificationTime: loaded.modificationTime,
                                anchors: rebased.anchors
                            )
                        ],
                        mode: .setPaths,
                        expectedCurrent: [normalizedRel: stored]
                    )
                }
                sourceSnapshotsByFullPath[liveFile.standardizedFullPath] = CachedSourceSnapshot(
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    payload: loaded
                )
                rebasedByFileID[liveFile.id] = WorkspaceSliceRebaseFileChange(
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    rootPath: rootPath,
                    fileID: liveFile.id,
                    relativePath: normalizedRel,
                    fullPath: liveFile.standardizedFullPath,
                    sourceSnapshot: cachedSource,
                    loadedSnapshot: loaded
                )
            }
        }

        // Drop cached snapshots for paths that no longer exist in this root.
        let liveFullPaths = Set(snapshot.files.map(\.standardizedFullPath))
        for (fullPath, cached) in sourceSnapshotsByFullPath where cached.rootID == event.rootID {
            if !liveFullPaths.contains(fullPath) {
                sourceSnapshotsByFullPath.removeValue(forKey: fullPath)
            }
        }

        return WorkspaceSliceRebaseBatchSummary(
            rootID: event.rootID,
            rootLifetimeID: event.rootLifetimeID,
            generation: max(event.generation, snapshot.generation),
            didFullRootResync: true,
            movedPaths: [],
            removedPaths: removedPaths.sorted(),
            rebasedFiles: Array(rebasedByFileID.values).sorted { $0.relativePath < $1.relativePath }
        )
    }

    // MARK: - Rename, Delete, Recreate, Modify Helpers

    private func resolveRenamePairs(
        removedRelPaths: Set<String>,
        upsertedByRelPath: [String: WorkspaceFileRecord],
        rootID: UUID,
        rootPath: String,
        scopes: [PartitionScope],
        store: WorkspaceFileContextStore
    ) async -> [(oldRel: String, newFile: WorkspaceFileRecord)] {
        if removedRelPaths.count == 1, upsertedByRelPath.count == 1,
           let oldRel = removedRelPaths.first,
           let newFile = upsertedByRelPath.values.first
        {
            return [(oldRel, newFile)]
        }

        guard !scopes.isEmpty else { return [] }
        // Collect stored slices for removed paths across scopes.
        var storedByRemovedPath: [String: PartitionStore.StoredSlices] = [:]
        for scope in scopes {
            let data = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            for relPath in removedRelPaths where storedByRemovedPath[relPath] == nil {
                if let stored = data[relPath], !stored.ranges.isEmpty {
                    storedByRemovedPath[relPath] = stored
                }
            }
        }
        guard !storedByRemovedPath.isEmpty else { return [] }

        var candidateTextsByRelPath: [String: String] = [:]
        for (relPath, _) in upsertedByRelPath {
            if let loaded = await loadValidatedSnapshot(store: store, rootID: rootID, relativePath: relPath) {
                candidateTextsByRelPath[relPath] = loaded.text
            }
        }

        var pairs: [(String, WorkspaceFileRecord)] = []
        var claimedDestinations = Set<String>()
        for oldRel in storedByRemovedPath.keys.sorted() {
            guard let stored = storedByRemovedPath[oldRel],
                  let anchors = stored.anchors, !anchors.isEmpty
            else { continue }
            let matchingDestinations = upsertedByRelPath.keys.sorted().filter { destRel in
                guard !claimedDestinations.contains(destRel),
                      let candidateText = candidateTextsByRelPath[destRel]
                else { return false }
                let result = SliceRebaseEngine.rebase(
                    oldText: nil,
                    newText: candidateText,
                    oldRanges: stored.ranges,
                    anchors: anchors
                )
                return !result.isStale && !result.rebased.isEmpty
            }
            if matchingDestinations.count == 1,
               let destRel = matchingDestinations.first,
               let newFile = upsertedByRelPath[destRel]
            {
                claimedDestinations.insert(destRel)
                pairs.append((oldRel, newFile))
            }
        }
        return pairs
    }

    private func migrateRenamedFileSlices(
        oldRel: String,
        newFile: WorkspaceFileRecord,
        rootID: UUID,
        rootLifetimeID: UUID?,
        rootPath: String,
        scopes: [PartitionScope],
        store: WorkspaceFileContextStore
    ) async {
        let newRel = newFile.standardizedRelativePath
        let oldFullPath = StandardizedPath.join(standardizedRoot: rootPath, standardizedRelativePath: oldRel)
        let priorSource = sourceSnapshotsByFullPath.removeValue(forKey: oldFullPath)?.payload
        if let priorSource {
            sourceSnapshotsByFullPath[newFile.standardizedFullPath] = CachedSourceSnapshot(
                rootID: rootID,
                rootLifetimeID: rootLifetimeID,
                payload: priorSource
            )
        }
        deletedTombstonesByKey.removeValue(forKey: tombstoneKey(rootPath: rootPath, relativePath: oldRel))
        deletedTombstonesByKey.removeValue(forKey: tombstoneKey(rootPath: rootPath, relativePath: newRel))

        guard !scopes.isEmpty else { return }
        var loadedDestination: WorkspaceSliceRebaseSourceSnapshotPayload?
        for scope in scopes {
            let data = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            guard let stored = data[oldRel], !stored.ranges.isEmpty else { continue }
            _ = try? await sliceCoordinator.moveSliceState(
                rootPath: rootPath,
                oldRelativePath: oldRel,
                newRelativePath: newRel,
                scope: scope
            )
            // If content changed alongside the rename, rebase the migrated slices against the destination text.
            if loadedDestination == nil {
                loadedDestination = await loadValidatedSnapshot(store: store, rootID: rootID, relativePath: newRel)
            }
            if let loaded = loadedDestination {
                let oldText = resolveOldText(sourceSnapshot: priorSource, stored: stored)
                if oldText != loaded.text {
                    let movedData = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
                    if let movedStored = movedData[newRel], !movedStored.ranges.isEmpty {
                        let rebased = rebaseAndBuildAnchors(
                            oldText: oldText,
                            newText: loaded.text,
                            stored: movedStored
                        )
                        if !rebased.isStale {
                            _ = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                                forRootPath: rootPath,
                                scope: scope,
                                updates: [
                                    newRel: PartitionStore.SliceUpdate(
                                        ranges: rebased.ranges,
                                        fileModificationTime: loaded.modificationTime,
                                        anchors: rebased.anchors
                                    )
                                ],
                                mode: .setPaths,
                                expectedCurrent: [newRel: movedStored]
                            )
                        }
                    }
                }
                sourceSnapshotsByFullPath[newFile.standardizedFullPath] = CachedSourceSnapshot(
                    rootID: rootID,
                    rootLifetimeID: rootLifetimeID,
                    payload: loaded
                )
            }
        }
    }

    private func handleDeletedFileSlices(
        relativePath: String,
        rootID: UUID,
        rootLifetimeID: UUID?,
        rootPath: String,
        scopes: [PartitionScope]
    ) async -> Bool {
        let fullPath = StandardizedPath.join(standardizedRoot: rootPath, standardizedRelativePath: relativePath)
        let priorSource = sourceSnapshotsByFullPath.removeValue(forKey: fullPath)?.payload
        guard !scopes.isEmpty else { return false }

        var removedEntries: [(scope: PartitionScope, stored: PartitionStore.StoredSlices)] = []
        for scope in scopes {
            let data = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            guard let stored = data[relativePath], !stored.ranges.isEmpty else { continue }
            let applied = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                forRootPath: rootPath,
                scope: scope,
                updates: [
                    relativePath: PartitionStore.SliceUpdate(
                        ranges: [],
                        fileModificationTime: stored.fileModificationTime,
                        anchors: []
                    )
                ],
                mode: .setPaths,
                expectedCurrent: [relativePath: stored]
            )
            if applied != nil {
                removedEntries.append((scope: scope, stored: stored))
            }
        }

        guard !removedEntries.isEmpty else { return false }
        recordDeletedTombstone(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            rootPath: rootPath,
            relativePath: relativePath,
            entries: removedEntries,
            sourceSnapshot: priorSource
        )
        return true
    }

    private func handleRecreatedOrUpsertedFileSlices(
        file: WorkspaceFileRecord,
        rootID: UUID,
        rootLifetimeID: UUID?,
        rootPath: String,
        scopes: [PartitionScope],
        store: WorkspaceFileContextStore
    ) async -> WorkspaceSliceRebaseFileChange? {
        let relPath = file.standardizedRelativePath
        let key = tombstoneKey(rootPath: rootPath, relativePath: relPath)
        let tombstone = deletedTombstonesByKey.removeValue(forKey: key)

        // Check whether any existing persisted scope still holds slices for this path (same-batch recreate).
        var existingEntries: [(scope: PartitionScope, stored: PartitionStore.StoredSlices)] = []
        for scope in scopes {
            let data = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            if let stored = data[relPath], !stored.ranges.isEmpty {
                existingEntries.append((scope: scope, stored: stored))
            }
        }

        guard !existingEntries.isEmpty || tombstone != nil else { return nil }
        guard let loaded = await loadValidatedSnapshot(store: store, rootID: rootID, relativePath: relPath) else {
            return nil
        }

        let priorSource = sourceSnapshotsByFullPath[file.standardizedFullPath]?.payload ?? tombstone?.sourceSnapshot
        var didUpdateAnyScope = false

        // Rebase any still-persisted scopes (same-batch recreate/replace).
        for (scope, stored) in existingEntries {
            let oldText = resolveOldText(sourceSnapshot: priorSource, stored: stored)
            let rebased = rebaseAndBuildAnchors(oldText: oldText, newText: loaded.text, stored: stored)
            guard !rebased.isStale else { continue }
            let applied = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                forRootPath: rootPath,
                scope: scope,
                updates: [
                    relPath: PartitionStore.SliceUpdate(
                        ranges: rebased.ranges,
                        fileModificationTime: loaded.modificationTime,
                        anchors: rebased.anchors
                    )
                ],
                mode: .setPaths,
                expectedCurrent: [relPath: stored]
            )
            if applied != nil {
                didUpdateAnyScope = true
            }
        }

        // Restore & rebase tombstoned scopes from a preceding delete+recreate (only if that scope has no newer slices).
        if let tombstone {
            let existingScopeSet = Set(existingEntries.map(\.scope))
            for (scope, stored) in tombstone.entries where !existingScopeSet.contains(scope) {
                let currentData = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
                guard currentData[relPath] == nil else { continue }
                let oldText = resolveOldText(sourceSnapshot: priorSource, stored: stored)
                let rebased = rebaseAndBuildAnchors(oldText: oldText, newText: loaded.text, stored: stored)
                guard !rebased.isStale, !rebased.ranges.isEmpty else { continue }
                let applied = try? await sliceCoordinator.applyPartitionUpdates(
                    forRootPath: rootPath,
                    scope: scope,
                    updates: [
                        relPath: PartitionStore.SliceUpdate(
                            ranges: rebased.ranges,
                            fileModificationTime: loaded.modificationTime,
                            anchors: rebased.anchors
                        )
                    ],
                    mode: .setPaths
                )
                if applied != nil {
                    didUpdateAnyScope = true
                }
            }
        }

        sourceSnapshotsByFullPath[file.standardizedFullPath] = CachedSourceSnapshot(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            payload: loaded
        )
        guard didUpdateAnyScope else { return nil }
        return WorkspaceSliceRebaseFileChange(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            rootPath: rootPath,
            fileID: file.id,
            relativePath: relPath,
            fullPath: file.standardizedFullPath,
            sourceSnapshot: priorSource,
            loadedSnapshot: loaded
        )
    }

    private func handleModifiedFileSlices(
        file: WorkspaceFileRecord,
        rootID: UUID,
        rootLifetimeID: UUID?,
        rootPath: String,
        scopes: [PartitionScope],
        store: WorkspaceFileContextStore
    ) async -> WorkspaceSliceRebaseFileChange? {
        let relPath = file.standardizedRelativePath
        let priorSource = sourceSnapshotsByFullPath[file.standardizedFullPath]?.payload

        var scopeEntries: [(scope: PartitionScope, stored: PartitionStore.StoredSlices)] = []
        for scope in scopes {
            let data = await sliceCoordinator.loadSlices(forRootPath: rootPath, scope: scope)
            if let stored = data[relPath], !stored.ranges.isEmpty {
                scopeEntries.append((scope: scope, stored: stored))
            }
        }

        // Skip disk content read if no persisted partition holds slices and we have no tracked source snapshot
        // for open-window tab rebasing.
        guard !scopeEntries.isEmpty || priorSource != nil else { return nil }
        guard let loaded = await loadValidatedSnapshot(store: store, rootID: rootID, relativePath: relPath) else {
            return nil
        }

        for (scope, stored) in scopeEntries {
            let oldText = resolveOldText(sourceSnapshot: priorSource, stored: stored)
            guard oldText != loaded.text else { continue }
            let rebased = rebaseAndBuildAnchors(oldText: oldText, newText: loaded.text, stored: stored)
            guard !rebased.isStale else { continue }
            _ = try? await sliceCoordinator.applyPartitionUpdatesIfCurrent(
                forRootPath: rootPath,
                scope: scope,
                updates: [
                    relPath: PartitionStore.SliceUpdate(
                        ranges: rebased.ranges,
                        fileModificationTime: loaded.modificationTime,
                        anchors: rebased.anchors
                    )
                ],
                mode: .setPaths,
                expectedCurrent: [relPath: stored]
            )
        }

        sourceSnapshotsByFullPath[file.standardizedFullPath] = CachedSourceSnapshot(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            payload: loaded
        )

        return WorkspaceSliceRebaseFileChange(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            rootPath: rootPath,
            fileID: file.id,
            relativePath: relPath,
            fullPath: file.standardizedFullPath,
            sourceSnapshot: priorSource,
            loadedSnapshot: loaded
        )
    }

    // MARK: - Internal State & Snapshot Helpers

    private func seedSourceSnapshots(from event: WorkspaceAppliedIndexBatchEvent) {
        for (_, snapshot) in event.modifiedFileSourceSnapshotsByID {
            guard snapshot.rootID == event.rootID else { continue }
            if let rootLifetimeID = event.rootLifetimeID, snapshot.rootLifetimeID != rootLifetimeID {
                continue
            }
            if sourceSnapshotsByFullPath[snapshot.fullPath] == nil {
                sourceSnapshotsByFullPath[snapshot.fullPath] = CachedSourceSnapshot(
                    rootID: event.rootID,
                    rootLifetimeID: event.rootLifetimeID,
                    payload: WorkspaceSliceRebaseSourceSnapshotPayload(
                        text: snapshot.text,
                        modificationTime: snapshot.modificationTime
                    )
                )
            }
        }
    }

    private func loadValidatedSnapshot(
        store: WorkspaceFileContextStore,
        rootID: UUID,
        relativePath: String
    ) async -> WorkspaceSliceRebaseSourceSnapshotPayload? {
        for _ in 0 ..< 3 {
            guard !Task.isCancelled, !isStopped else { return nil }
            guard let loaded = try? await store.readValidatedContentSnapshot(
                rootID: rootID,
                relativePath: relativePath,
                workloadClass: .contentSearch
            ), let content = loaded.content
            else { continue }
            return WorkspaceSliceRebaseSourceSnapshotPayload(
                text: content,
                modificationTime: loaded.modificationDate.timeIntervalSince1970
            )
        }
        return nil
    }

    private func resolveOldText(
        sourceSnapshot: WorkspaceSliceRebaseSourceSnapshotPayload?,
        stored: PartitionStore.StoredSlices
    ) -> String? {
        guard let sourceSnapshot else { return nil }
        guard let storedTime = stored.fileModificationTime else { return sourceSnapshot.text }
        return abs(storedTime - sourceSnapshot.modificationTime) <= Self.sliceTimestampTolerance
            ? sourceSnapshot.text
            : nil
    }

    private func rebaseAndBuildAnchors(
        oldText: String?,
        newText: String,
        stored: PartitionStore.StoredSlices
    ) -> (ranges: [LineRange], anchors: [SliceAnchor]?, isStale: Bool) {
        let result = SliceRebaseEngine.rebase(
            oldText: oldText,
            newText: newText,
            oldRanges: stored.ranges,
            anchors: stored.anchors
        )
        guard !result.isStale else {
            return (stored.ranges, stored.anchors, true)
        }
        let normalizedRanges = SliceRangeMath.normalize(result.rebased)
        let anchors: [SliceAnchor]? = normalizedRanges.isEmpty
            ? nil
            : SliceRebaseEngine.buildAnchors(content: newText, ranges: normalizedRanges)
        return (normalizedRanges, anchors, false)
    }

    private func tombstoneKey(rootPath: String, relativePath: String) -> String {
        "\(StandardizedPath.absolute(rootPath))\u{0}\(StandardizedPath.relative(relativePath))"
    }

    private func recordDeletedTombstone(
        rootID: UUID,
        rootLifetimeID: UUID?,
        rootPath: String,
        relativePath: String,
        entries: [(scope: PartitionScope, stored: PartitionStore.StoredSlices)],
        sourceSnapshot: WorkspaceSliceRebaseSourceSnapshotPayload?
    ) {
        nextTombstoneOrdinal &+= 1
        let key = tombstoneKey(rootPath: rootPath, relativePath: relativePath)
        deletedTombstonesByKey[key] = DeletedSliceTombstone(
            rootID: rootID,
            rootLifetimeID: rootLifetimeID,
            rootPath: rootPath,
            relativePath: relativePath,
            entries: entries,
            sourceSnapshot: sourceSnapshot,
            ordinal: nextTombstoneOrdinal
        )
        while deletedTombstonesByKey.count > Self.maxDeletedTombstones {
            guard let oldestKey = deletedTombstonesByKey.min(by: { $0.value.ordinal < $1.value.ordinal })?.key else {
                break
            }
            deletedTombstonesByKey.removeValue(forKey: oldestKey)
        }
    }

    private func clearState(forRootID rootID: UUID, rootLifetimeID: UUID?) {
        handledGenerationByRootLifetime = handledGenerationByRootLifetime.filter { key, _ in
            guard key.rootID == rootID else { return true }
            if let rootLifetimeID, key.rootLifetimeID != rootLifetimeID {
                return true
            }
            return false
        }
        latestHandledGenerationByRootID.removeValue(forKey: rootID)
        recentSummariesByRootID.removeValue(forKey: rootID)
        sourceSnapshotsByFullPath = sourceSnapshotsByFullPath.filter { _, cached in
            guard cached.rootID == rootID else { return true }
            if let rootLifetimeID, cached.rootLifetimeID != rootLifetimeID {
                return true
            }
            return false
        }
        deletedTombstonesByKey = deletedTombstonesByKey.filter { _, tombstone in
            guard tombstone.rootID == rootID else { return true }
            if let rootLifetimeID, tombstone.rootLifetimeID != rootLifetimeID {
                return true
            }
            return false
        }
    }

    private func recordHandled(
        summary: WorkspaceSliceRebaseBatchSummary,
        lifetimeKey: RootLifetimeKey
    ) {
        handledGenerationByRootLifetime[lifetimeKey] = max(
            handledGenerationByRootLifetime[lifetimeKey] ?? 0,
            summary.generation
        )
        latestHandledGenerationByRootID[summary.rootID] = max(
            latestHandledGenerationByRootID[summary.rootID] ?? 0,
            summary.generation
        )
        var history = recentSummariesByRootID[summary.rootID, default: []]
        history.append(summary)
        if history.count > Self.maxCachedSummariesPerRoot {
            history.removeFirst(history.count - Self.maxCachedSummariesPerRoot)
        }
        recentSummariesByRootID[summary.rootID] = history

        var satisfiedIDs: [UUID] = []
        for (id, waiter) in waiters where isSatisfied(
            rootID: waiter.rootID,
            rootLifetimeID: waiter.rootLifetimeID,
            targetGeneration: waiter.targetGeneration
        ) {
            satisfiedIDs.append(id)
        }
        for id in satisfiedIDs {
            if let waiter = waiters.removeValue(forKey: id) {
                waiter.continuation.resume(returning: latestSummary(forRootID: waiter.rootID, generation: waiter.targetGeneration))
            }
        }
    }

    private func resumeWaitersForRootUnload(
        rootID: UUID,
        rootLifetimeID: UUID?,
        summary: WorkspaceSliceRebaseBatchSummary
    ) {
        let matchingIDs = waiters.values.compactMap { waiter -> UUID? in
            guard waiter.rootID == rootID else { return nil }
            if let rootLifetimeID, let waiterLifetime = waiter.rootLifetimeID, waiterLifetime != rootLifetimeID {
                return nil
            }
            return waiter.id
        }
        for id in matchingIDs {
            if let waiter = waiters.removeValue(forKey: id) {
                waiter.continuation.resume(returning: summary)
            }
        }
    }

    private func isSatisfied(
        rootID: UUID,
        rootLifetimeID: UUID?,
        targetGeneration: UInt64
    ) -> Bool {
        if let rootLifetimeID {
            return (handledGenerationByRootLifetime[RootLifetimeKey(rootID: rootID, rootLifetimeID: rootLifetimeID)] ?? 0)
                >= targetGeneration
        }
        return (latestHandledGenerationByRootID[rootID] ?? 0) >= targetGeneration
    }

    private func latestSummary(
        forRootID rootID: UUID,
        generation: UInt64
    ) -> WorkspaceSliceRebaseBatchSummary? {
        guard let history = recentSummariesByRootID[rootID] else { return nil }
        return history.last { $0.generation == generation } ?? history.last { $0.generation >= generation }
    }

    // MARK: - Testing Hooks

    #if DEBUG
        package func setWillProcessEventHandlerForTesting(
            _ handler: (@Sendable (WorkspaceAppliedIndexBatchEvent) async -> Void)?
        ) {
            willProcessEventHandler = handler
        }

        package func setDidHandleEventHandlerForTesting(
            _ handler: (@Sendable (WorkspaceSliceRebaseBatchSummary) async -> Void)?
        ) {
            didHandleEventHandler = handler
        }

        package func setDidStopHandlerForTesting(_ handler: (@Sendable () -> Void)?) {
            didStopHandler = handler
        }

        package func isStoppedForTesting() -> Bool {
            isStopped
        }

        package func resyncedRootIDsForTesting() -> [UUID] {
            resyncedRootIDs
        }

        package func handledGenerationForTesting(rootID: UUID, rootLifetimeID: UUID? = nil) -> UInt64 {
            if let rootLifetimeID {
                return handledGenerationByRootLifetime[RootLifetimeKey(rootID: rootID, rootLifetimeID: rootLifetimeID)] ?? 0
            }
            return latestHandledGenerationByRootID[rootID] ?? 0
        }
    #endif
}
