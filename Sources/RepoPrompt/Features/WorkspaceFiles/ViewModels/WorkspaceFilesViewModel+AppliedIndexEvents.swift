import AppKit
import Combine
import Foundation
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI
#if DEBUG || EDIT_FLOW_PERF
    import os
#endif

@MainActor
extension WorkspaceFilesViewModel {
    func subscribeToWorkspaceStoreDeltaEvents() {
        // Capture the store (not self) and re-acquire self per event so a
        // closed window's view model is released once nothing else retains it;
        // deinit then cancels this task, which finishes the stream iterator.
        // The per-iteration `guard let self` is load-bearing: buffered events
        // can still be delivered after cancellation, and must not reach a dead
        // VM. These tasks are only ever cancelled from deinit — never cancel
        // them while the VM is alive (a mid-apply cancel could half-apply a
        // projection).
        let store = workspaceFileContextStore
        workspaceStoreDeltaBridgeTask = Task { [weak self, store] in
            let stream = await store.appliedIndexEvents()
            for await event in stream {
                guard let self, !Task.isCancelled, workspaceFileContextStore === store else { return }
                await handleWorkspaceAppliedIndexEvent(event)
            }
        }
    }

    struct WorkspaceAppliedIndexModificationTargets {
        let filesByID: [UUID: FileViewModel]
        let foldersByID: [UUID: FolderViewModel]
    }

    private enum WorkspaceAppliedIndexModificationResolution {
        case targets(WorkspaceAppliedIndexModificationTargets)
        case requiresCanonicalResync
        case rootNoLongerCurrent
    }

    @MainActor
    func handleWorkspaceAppliedIndexEvent(_ event: WorkspaceAppliedIndexBatchEvent) async {
        #if DEBUG
            if let appliedIndexProjectionWillHandleHandler {
                await appliedIndexProjectionWillHandleHandler(event.rootID, event.generation)
            }
        #endif

        guard !Task.isCancelled else { return }
        await recordHiddenSessionRootAppliedIndexEvent(event)
        guard let (rootKey, targetRootVM) = currentWorkspaceAppliedIndexRoot(for: event) else { return }
        let handledGeneration = appliedIndexProjectionHandledGenerationByRootID[event.rootID] ?? 0
        guard event.generation > handledGeneration else { return }

        if event.isRootUnload {
            _ = detachRootShellReferences(targetRootVM)
            recordHandledWorkspaceAppliedIndexEvent()
            return
        }

        let nextExpectedGeneration = handledGeneration &+ 1
        if event.requiresFullResync || event.generation != nextExpectedGeneration {
            _ = await resyncAndRecordWorkspaceAppliedIndexProjection(
                for: event,
                rootKey: rootKey,
                targetRootVM: targetRootVM
            )
            return
        }

        let modificationTargets: WorkspaceAppliedIndexModificationTargets
        switch await resolveContiguousWorkspaceAppliedIndexModificationTargets(
            for: event,
            rootKey: rootKey,
            targetRootVM: targetRootVM
        ) {
        case let .targets(resolvedTargets):
            modificationTargets = resolvedTargets
        case .requiresCanonicalResync:
            _ = await resyncAndRecordWorkspaceAppliedIndexProjection(
                for: event,
                rootKey: rootKey,
                targetRootVM: targetRootVM
            )
            return
        case .rootNoLongerCurrent:
            return
        }

        guard await applyWorkspaceAppliedIndexEvent(
            event,
            rootKey: rootKey,
            targetRootVM: targetRootVM,
            useCanonicalSnapshotMetadata: false,
            modificationTargets: modificationTargets
        ) else { return }
        #if DEBUG
            MCPApplyEditsRebaseProbeRecorder.recordProjectionModification(
                rootID: event.rootID,
                fileIDs: event.modifiedFileIDs,
                generation: event.generation
            )
        #endif
        appliedIndexProjectionHandledGenerationByRootID[event.rootID] = event.generation
        recordHandledWorkspaceAppliedIndexEvent()
    }

    @MainActor
    private func recordHiddenSessionRootAppliedIndexEvent(
        _ event: WorkspaceAppliedIndexBatchEvent
    ) async {
        guard let rootLifetimeID = event.rootLifetimeID else { return }
        let lifetimeKey = HiddenSessionRootLifetimeKey(
            rootID: event.rootID,
            rootLifetimeID: rootLifetimeID
        )
        if event.isRootUnload {
            hiddenSessionHandledGenerationByRootLifetime.removeValue(forKey: lifetimeKey)
            return
        }
        let handled = hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] ?? 0
        guard event.generation > handled else { return }
        _ = await workspaceFileContextStore.waitForSliceRebaseWorker(
            rootID: event.rootID,
            rootLifetimeID: rootLifetimeID,
            throughGeneration: event.generation
        )
        hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] = max(
            hiddenSessionHandledGenerationByRootLifetime[lifetimeKey] ?? 0,
            event.generation
        )
    }

    @MainActor
    private func applyWorkerSliceRebasesToOpenTabsIfNeeded(
        for event: WorkspaceAppliedIndexBatchEvent,
        fallbackSourceSnapshotsByFileID: [UUID: WorkspaceSliceRebaseSourceSnapshotPayload]
    ) async {
        guard let workspaceManager else { return }
        let summary = await workspaceFileContextStore.waitForSliceRebaseWorker(
            rootID: event.rootID,
            rootLifetimeID: event.rootLifetimeID,
            throughGeneration: event.generation
        )
        guard let worker = await workspaceFileContextStore.sliceRebaseWorkerIfStarted(),
              let summary,
              !summary.rebasedFiles.isEmpty
        else { return }
        for fileChange in summary.rebasedFiles {
            let source = fileChange.sourceSnapshot ?? fallbackSourceSnapshotsByFileID[fileChange.fileID]
            let oldText = source?.text ?? fileChange.loadedSnapshot.text
            let newText = fileChange.loadedSnapshot.text
            await workspaceManager.rebaseSlicesForFileAcrossTabs(
                fullPath: fileChange.fullPath,
                change: .init(
                    filePath: fileChange.fullPath,
                    source: source?.modificationTime ?? fileChange.loadedSnapshot.modificationTime,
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

    @MainActor
    private func currentWorkspaceAppliedIndexRoot(
        for event: WorkspaceAppliedIndexBatchEvent
    ) -> (rootKey: RootKey, root: FolderViewModel)? {
        let rootKey = rootKey(forPath: event.rootPath)
        guard workspaceFileContextRootsByRootKey[rootKey]?.id == event.rootID,
              let root = rootFolders.first(where: { $0.id == event.rootID }),
              root.standardizedFullPath == rootKey,
              fileHierarchyIndex.foldersByID[event.rootID] === root
        else {
            return nil
        }
        return (rootKey, root)
    }

    @MainActor
    private func isCurrentWorkspaceAppliedIndexRoot(
        for event: WorkspaceAppliedIndexBatchEvent,
        targetRootVM: FolderViewModel
    ) -> Bool {
        guard !Task.isCancelled,
              let current = currentWorkspaceAppliedIndexRoot(for: event)
        else {
            return false
        }
        return current.root === targetRootVM
    }

    @MainActor
    func isCurrentAttachedRoot(
        _ root: FolderViewModel,
        expectedRootID: UUID? = nil
    ) -> Bool {
        guard !Task.isCancelled else { return false }
        let rootKey = StandardizedPath.absolute(root.standardizedFullPath)
        let rootID = expectedRootID ?? root.id
        return root.id == rootID
            && workspaceFileContextRootsByRootKey[rootKey]?.id == rootID
            && rootFolders.contains(where: { $0 === root })
            && fileHierarchyIndex.foldersByID[rootID] === root
            && fileHierarchyIndex.foldersByFullPath[rootKey] === root
    }

    @MainActor
    private func recordHandledWorkspaceAppliedIndexEvent() {
        #if DEBUG
            appliedIndexProjectionHandledEventCount += 1
            notifyAppliedIndexProjectionStateChanged()
        #endif
    }

    @MainActor
    private func resyncAndRecordWorkspaceAppliedIndexProjection(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> Bool {
        guard let resyncedGeneration = await resyncWorkspaceAppliedIndexProjection(
            for: event,
            rootKey: rootKey,
            targetRootVM: targetRootVM
        ) else {
            return false
        }
        appliedIndexProjectionHandledGenerationByRootID[event.rootID] = resyncedGeneration
        #if DEBUG
            appliedIndexProjectionCanonicalResyncCount += 1
        #endif
        recordHandledWorkspaceAppliedIndexEvent()
        return true
    }

    @MainActor
    private func resolveContiguousWorkspaceAppliedIndexModificationTargets(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> WorkspaceAppliedIndexModificationResolution {
        var filesByID: [UUID: FileViewModel] = [:]
        filesByID.reserveCapacity(event.modifiedFileIDs.count)
        var missingFileIDs: [UUID] = []
        missingFileIDs.reserveCapacity(event.modifiedFileIDs.count)
        for fileID in event.modifiedFileIDs {
            guard let file = projectedFileForAppliedIndexModification(id: fileID) else {
                missingFileIDs.append(fileID)
                continue
            }
            guard isConsistentProjectedFile(file, id: fileID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
            filesByID[fileID] = file
        }

        var foldersByID: [UUID: FolderViewModel] = [:]
        foldersByID.reserveCapacity(event.modifiedFolderIDs.count)
        var missingFolderIDs: [UUID] = []
        missingFolderIDs.reserveCapacity(event.modifiedFolderIDs.count)
        for folderID in event.modifiedFolderIDs {
            guard let folder = projectedFolderForAppliedIndexModification(id: folderID) else {
                missingFolderIDs.append(folderID)
                continue
            }
            guard isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
            foldersByID[folderID] = folder
        }

        guard !missingFileIDs.isEmpty || !missingFolderIDs.isEmpty else {
            return .targets(WorkspaceAppliedIndexModificationTargets(
                filesByID: filesByID,
                foldersByID: foldersByID
            ))
        }

        guard let lookup = await workspaceFileContextStore.appliedIndexRecordLookup(
            rootID: event.rootID,
            fileIDs: missingFileIDs,
            folderIDs: missingFolderIDs
        ),
            lookup.root.id == event.rootID,
            lookup.root.standardizedFullPath == rootKey,
            lookup.generation >= event.generation
        else {
            return .requiresCanonicalResync
        }
        guard !Task.isCancelled,
              let current = currentWorkspaceAppliedIndexRoot(for: event),
              current.root === targetRootVM
        else {
            return .rootNoLongerCurrent
        }

        for (fileID, file) in filesByID {
            guard isConsistentProjectedFile(file, id: fileID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
        }
        for (folderID, folder) in foldersByID {
            guard isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey) else {
                return .requiresCanonicalResync
            }
        }

        for fileID in missingFileIDs {
            guard let record = lookup.filesByID[fileID] else {
                return .requiresCanonicalResync
            }
            let fileByID = fileHierarchyIndex.filesByID[fileID]
            let fileByPath = fileHierarchyIndex.filesByFullPath[record.standardizedFullPath]
            switch (fileByID, fileByPath) {
            case (nil, nil):
                continue
            case let (idFile?, pathFile?) where idFile === pathFile
                && isConsistentProjectedFile(
                    idFile,
                    id: fileID,
                    rootKey: rootKey,
                    expectedFullPath: record.standardizedFullPath
                ):
                filesByID[fileID] = idFile
            default:
                return .requiresCanonicalResync
            }
        }

        for folderID in missingFolderIDs {
            guard let record = lookup.foldersByID[folderID] else {
                return .requiresCanonicalResync
            }
            let folderByID = fileHierarchyIndex.foldersByID[folderID]
            let folderByPath = fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath]
            switch (folderByID, folderByPath) {
            case (nil, nil):
                continue
            case let (idFolder?, pathFolder?) where idFolder === pathFolder
                && isConsistentProjectedFolder(
                    idFolder,
                    id: folderID,
                    rootKey: rootKey,
                    expectedFullPath: record.standardizedFullPath
                ):
                foldersByID[folderID] = idFolder
            default:
                return .requiresCanonicalResync
            }
        }

        return .targets(WorkspaceAppliedIndexModificationTargets(
            filesByID: filesByID,
            foldersByID: foldersByID
        ))
    }

    @MainActor
    private func resolveStrictWorkspaceAppliedIndexModificationTargets(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey
    ) -> WorkspaceAppliedIndexModificationTargets? {
        var filesByID: [UUID: FileViewModel] = [:]
        filesByID.reserveCapacity(event.modifiedFileIDs.count)
        for fileID in event.modifiedFileIDs {
            guard let file = projectedFileForAppliedIndexModification(id: fileID),
                  isConsistentProjectedFile(file, id: fileID, rootKey: rootKey)
            else {
                return nil
            }
            filesByID[fileID] = file
        }

        var foldersByID: [UUID: FolderViewModel] = [:]
        foldersByID.reserveCapacity(event.modifiedFolderIDs.count)
        for folderID in event.modifiedFolderIDs {
            guard let folder = projectedFolderForAppliedIndexModification(id: folderID),
                  isConsistentProjectedFolder(folder, id: folderID, rootKey: rootKey)
            else {
                return nil
            }
            foldersByID[folderID] = folder
        }
        return WorkspaceAppliedIndexModificationTargets(filesByID: filesByID, foldersByID: foldersByID)
    }

    @MainActor
    private func isConsistentProjectedFile(
        _ file: FileViewModel,
        id: UUID,
        rootKey: RootKey,
        expectedFullPath: String? = nil
    ) -> Bool {
        file.id == id
            && file.standardizedRootFolderPath == rootKey
            && (expectedFullPath.map { file.standardizedFullPath == $0 } ?? true)
            && fileHierarchyIndex.filesByID[id] === file
            && fileHierarchyIndex.filesByFullPath[file.standardizedFullPath] === file
    }

    @MainActor
    private func isConsistentProjectedFolder(
        _ folder: FolderViewModel,
        id: UUID,
        rootKey: RootKey,
        expectedFullPath: String? = nil
    ) -> Bool {
        folder.id == id
            && StandardizedPath.absolute(folder.rootPath) == rootKey
            && (expectedFullPath.map { folder.standardizedFullPath == $0 } ?? true)
            && fileHierarchyIndex.foldersByID[id] === folder
            && fileHierarchyIndex.foldersByFullPath[folder.standardizedFullPath] === folder
    }

    @MainActor
    private func resyncWorkspaceAppliedIndexProjection(
        for event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel
    ) async -> UInt64? {
        guard let snapshot = await workspaceFileContextStore.appliedIndexRootSnapshot(rootID: event.rootID),
              snapshot.root.id == event.rootID,
              snapshot.root.standardizedFullPath == rootKey,
              snapshot.generation >= event.generation,
              let current = currentWorkspaceAppliedIndexRoot(for: event),
              current.root === targetRootVM
        else {
            return nil
        }

        rebuildFileHierarchyIndex(for: targetRootVM)

        let canonicalFilePaths = Set(snapshot.files.map(\.standardizedFullPath))
        let canonicalFolderPaths = Set(snapshot.folders.map(\.standardizedFullPath)).union([rootKey])
        let currentFilePaths = fileHierarchyIndex.filePathsByRoot[rootKey]
            ?? Set(fileHierarchyIndex.filesByFullPath.keys.filter { StandardizedPath.isDescendant($0, of: rootKey) })
        let currentFolderPaths = fileHierarchyIndex.folderPathsByRoot[rootKey]
            ?? Set(fileHierarchyIndex.foldersByFullPath.keys.filter { StandardizedPath.isDescendant($0, of: rootKey) })

        let upsertedFiles = snapshot.files.filter { record in
            fileHierarchyIndex.filesByFullPath[record.standardizedFullPath]?.id != record.id
        }
        let upsertedFolders = snapshot.folders.filter { record in
            !record.standardizedRelativePath.isEmpty
                && fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath]?.id != record.id
        }
        let modifiedFileIDs = snapshot.files.compactMap { record -> UUID? in
            guard let modificationDate = record.modificationDate,
                  let currentFile = fileHierarchyIndex.filesByFullPath[record.standardizedFullPath],
                  currentFile.id == record.id,
                  currentFile.modificationDate != modificationDate
            else {
                return nil
            }
            return record.id
        }
        let modifiedFolderIDs = snapshot.folders.compactMap { record -> UUID? in
            guard !record.standardizedRelativePath.isEmpty,
                  let modificationDate = record.modificationDate,
                  let currentFolder = fileHierarchyIndex.foldersByFullPath[record.standardizedFullPath],
                  currentFolder.id == record.id,
                  currentFolder.modificationDate != modificationDate
            else {
                return nil
            }
            return record.id
        }
        let removedFilePaths = currentFilePaths.subtracting(canonicalFilePaths).map {
            StandardizedPath.relative(String($0.dropFirst(rootKey.count)))
        }
        let removedFolderPaths = currentFolderPaths.subtracting(canonicalFolderPaths).map {
            StandardizedPath.relative(String($0.dropFirst(rootKey.count)))
        }

        guard !upsertedFiles.isEmpty || !upsertedFolders.isEmpty
            || !removedFilePaths.isEmpty || !removedFolderPaths.isEmpty
            || !modifiedFileIDs.isEmpty || !modifiedFolderIDs.isEmpty
        else {
            return snapshot.generation
        }

        let resyncEvent = WorkspaceAppliedIndexBatchEvent(
            rootID: event.rootID,
            rootPath: rootKey,
            generation: snapshot.generation,
            upsertedFiles: upsertedFiles,
            upsertedFolders: upsertedFolders,
            removedFilePaths: removedFilePaths,
            removedFolderPaths: removedFolderPaths,
            modifiedFileIDs: modifiedFileIDs,
            modifiedFolderIDs: modifiedFolderIDs
        )
        guard let modificationTargets = resolveStrictWorkspaceAppliedIndexModificationTargets(
            for: resyncEvent,
            rootKey: rootKey
        ), await applyWorkspaceAppliedIndexEvent(
            resyncEvent,
            rootKey: rootKey,
            targetRootVM: targetRootVM,
            useCanonicalSnapshotMetadata: true,
            modificationTargets: modificationTargets
        ) else {
            return nil
        }
        return snapshot.generation
    }

    @MainActor
    private func applyWorkspaceAppliedIndexEvent(
        _ event: WorkspaceAppliedIndexBatchEvent,
        rootKey: RootKey,
        targetRootVM: FolderViewModel,
        useCanonicalSnapshotMetadata: Bool,
        modificationTargets: WorkspaceAppliedIndexModificationTargets
    ) async -> Bool {
        guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
            return false
        }

        var needsIndexRebuild = useCanonicalSnapshotMetadata
        var topologyChanged = false
        var dirtyFolders: [UUID: FolderViewModel] = [:]
        var removedSubtrees: [RemovedFolderSubtree] = []
        let sortedFolders = WorkspaceAppliedIndexFolderOrdering.sorted(event.upsertedFolders)
        for folder in sortedFolders where folder.rootID == event.rootID && !folder.standardizedRelativePath.isEmpty {
            if let outcome = handleNewFolder(record: folder, onRootFolder: targetRootVM) {
                topologyChanged = true
                if let parent = outcome.parentFolderForStateRecompute {
                    dirtyFolders[parent.id] = parent
                }
            }
        }
        for file in event.upsertedFiles where file.rootID == event.rootID {
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            let outcome = await handleNewFile(
                record: file,
                onRootFolder: targetRootVM,
                useRecordModificationDateForExistingFile: useCanonicalSnapshotMetadata
            )
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            if let outcome {
                topologyChanged = true
                if let parent = outcome.parentFolderForStateRecompute {
                    dirtyFolders[parent.id] = parent
                }
            }
        }

        var removedFileFullPaths = Set(event.removedFilePaths.map {
            StandardizedPath.join(standardizedRoot: rootKey, standardizedRelativePath: $0)
        })
        for fileID in event.removedFileIDs {
            if let file = fileHierarchyIndex.filesByID[fileID], file.standardizedRootFolderPath == rootKey {
                removedFileFullPaths.insert(file.standardizedFullPath)
            }
        }
        for fullPath in removedFileFullPaths {
            guard let fileVM = findFileByFullPath(fullPath) else { continue }
            let formerParent = fileVM.parentFolder ?? parentFolderForRelativePath(fileVM.relativePath, under: targetRootVM)
            removeFileFromParentChildrenArray(fileVM)
            fileHierarchyIndex.removeFile(forKey: fullPath, expectedRootKey: rootKey)
            topologyChanged = true
            if let formerParent { dirtyFolders[formerParent.id] = formerParent }
        }

        var removedFolderRelativePaths = Set(event.removedFolderPaths.map(StandardizedPath.relative))
        for folderID in event.removedFolderIDs {
            if let folder = fileHierarchyIndex.foldersByID[folderID],
               folder !== targetRootVM,
               StandardizedPath.absolute(folder.rootPath) == rootKey
            {
                removedFolderRelativePaths.insert(folder.relativePath)
            }
        }
        var unmatchedRemovedFolderFullPaths = Set<String>()
        for path in removedFolderRelativePaths.sorted(by: { $0.count > $1.count }) where !path.isEmpty {
            if let removed = removeFolderRecursive(in: targetRootVM, relativePath: path) {
                removedSubtrees.append(removed)
                topologyChanged = true
                if let parent = removed.formerParentFolder ?? parentFolderForRelativePath(path, under: targetRootVM) {
                    dirtyFolders[parent.id] = parent
                }
            } else {
                let fullPath = StandardizedPath.join(
                    standardizedRoot: rootKey,
                    standardizedRelativePath: path
                )
                unmatchedRemovedFolderFullPaths.insert(fullPath)
            }
        }
        if !needsIndexRebuild,
           fileHierarchyIndex.hasIndexedPaths(inRemovedFolders: unmatchedRemovedFolderFullPaths, rootKey: rootKey)
        {
            needsIndexRebuild = true
        }
        if !removedSubtrees.isEmpty {
            let cleanupOutcome = performBatchedIncrementalRemovedSubtreeCleanup(removedSubtrees, rootKey: rootKey)
            if !cleanupOutcome.succeeded {
                needsIndexRebuild = true
            }
        }

        var fallbackSourceSnapshotsByFileID: [UUID: WorkspaceSliceRebaseSourceSnapshotPayload] = [:]
        for fileID in event.modifiedFileIDs {
            guard let fileVM = modificationTargets.filesByID[fileID] else { continue }
            if let sourceSnapshot = await trustworthySliceRebaseSourceSnapshot(for: fileVM) {
                fallbackSourceSnapshotsByFileID[fileID] = WorkspaceSliceRebaseSourceSnapshotPayload(
                    text: sourceSnapshot.text,
                    modificationTime: sourceSnapshot.modificationTime
                )
            }
            let date: Date
            do {
                date = try await workspaceFileContextStore.fileModificationDate(
                    rootID: event.rootID,
                    relativePath: fileVM.relativePath
                )
            } catch {
                date = Date()
            }
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            await fileVM.setModificationDate(date, forceInvalidation: true)
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
        }
        if !event.modifiedFileIDs.isEmpty {
            await applyWorkerSliceRebasesToOpenTabsIfNeeded(
                for: event,
                fallbackSourceSnapshotsByFileID: fallbackSourceSnapshotsByFileID
            )
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
        }
        for folderID in event.modifiedFolderIDs {
            guard let folderVM = modificationTargets.foldersByID[folderID] else { continue }
            let date = try? await workspaceFileContextStore.itemModificationDateIfAvailable(
                rootID: event.rootID,
                relativePath: folderVM.relativePath
            )
            guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
                return false
            }
            if let date {
                folderVM.setModificationDate(date)
            }
        }

        guard isCurrentWorkspaceAppliedIndexRoot(for: event, targetRootVM: targetRootVM) else {
            return false
        }
        flushPendingInserts()
        if topologyChanged {
            if dirtyFolders.isEmpty {
                _ = updateFolderStateRecursive(targetRootVM)
            } else {
                recomputeAncestorStates(startingAtFolders: Array(dirtyFolders.values))
            }
        }
        if needsIndexRebuild {
            rebuildFileHierarchyIndex(for: targetRootVM)
        }
        publishRootFoldersChanged()
        fileSystemDeltasAppliedPublisher.send(FileSystemDeltasAppliedEvent(rootKey: rootKey, deltas: []))
        invalidateStaticSnapshot(forRootFullPath: targetRootVM.standardizedFullPath)
        return true
    }

    @MainActor
    private func projectedFileForAppliedIndexModification(id: UUID) -> FileViewModel? {
        #if DEBUG
            appliedIndexProjectionDirectFileIDLookupCount += 1
        #endif
        let file = fileHierarchyIndex.filesByID[id]
        #if DEBUG
            if file == nil { appliedIndexProjectionDirectIDLookupMissCount += 1 }
        #endif
        return file
    }

    @MainActor
    private func projectedFolderForAppliedIndexModification(id: UUID) -> FolderViewModel? {
        #if DEBUG
            appliedIndexProjectionDirectFolderIDLookupCount += 1
        #endif
        let folder = fileHierarchyIndex.foldersByID[id]
        #if DEBUG
            if folder == nil { appliedIndexProjectionDirectIDLookupMissCount += 1 }
        #endif
        return folder
    }

    func cancelAllLoadingTasks() {
        invalidateAllRootLoadTokens()
        // Cancel the currently running folder loading task, if any.
        currentFolderLoadingTask?.cancel()
        currentFolderLoadingTask = nil
        currentFolderLoadingTaskID = nil

        // Remove any partially added folder.
        removeFolderBeingAdded()

        // Update the loading state.
        setIsLoading(false)
    }

    func waitForAllLoadsToFinish() async {
        print("waitForAllLoadsToFinish() is now a no-op in the absence of tracked tasks.")
        await MainActor.run {
            setIsLoading(false)
        }
    }
}
