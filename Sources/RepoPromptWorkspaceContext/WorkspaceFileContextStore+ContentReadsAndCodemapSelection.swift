import CoreServices
import Dispatch
import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceCore
#if DEBUG
    import CryptoKit
#endif

package extension WorkspaceFileContextStore {
    func file(rootID: UUID, relativePath: String) -> WorkspaceFileRecord? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        guard let fileID = state.fileIDsByRelativePath[key] else { return nil }
        return filesByID[fileID]
    }

    func folder(rootID: UUID, relativePath: String) -> WorkspaceFolderRecord? {
        guard let state = rootStatesByID[rootID] else { return nil }
        let key = StandardizedPath.relative(relativePath)
        guard let folderID = state.folderIDsByRelativePath[key] else { return nil }
        return foldersByID[folderID]
    }

    func cachedSearchContentSnapshot(
        for expectedRecord: WorkspaceFileRecord
    ) async -> FileSearchContentSnapshot {
        guard publishedSeededAuthorityIsQueryable(rootID: expectedRecord.rootID) else {
            return staleSearchContentSnapshot(for: expectedRecord)
        }
        guard let current = file(
            rootID: expectedRecord.rootID,
            relativePath: expectedRecord.standardizedRelativePath
        ), current.id == expectedRecord.id else {
            return staleSearchContentSnapshot(for: expectedRecord)
        }
        let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
        let cacheKey = WorkspaceSearchContentCacheKey(
            rootID: current.rootID,
            fileID: current.id,
            standardizedRelativePath: current.standardizedRelativePath
        )
        guard let cached = await searchDecodedContentCache.cachedSnapshot(
            for: cacheKey,
            invalidationEpoch: epoch
        ), searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
            return staleSearchContentSnapshot(for: current)
        }
        if let state = rootStatesByID[current.rootID] {
            retainSliceRebaseSource(
                content: cached.content,
                modificationDate: cached.modificationDate,
                file: current,
                rootLifetimeID: state.lifetimeID
            )
        }
        return FileSearchContentSnapshot(
            content: cached.content,
            contentRevision: cached.revision,
            modificationDate: cached.modificationDate,
            isFresh: true
        )
    }

    internal func searchContentSnapshot(
        for expectedRecord: WorkspaceFileRecord,
        freshnessPolicy: FileContentFreshnessPolicy = .validateDiskMetadata
    ) async throws -> FileSearchContentSnapshot {
        try await requirePublishedSeededAuthorityFresh(rootID: expectedRecord.rootID)
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard let state = rootStatesByID[expectedRecord.rootID],
                  let current = file(rootID: expectedRecord.rootID, relativePath: expectedRecord.standardizedRelativePath),
                  current.id == expectedRecord.id
            else {
                return staleSearchContentSnapshot(for: expectedRecord)
            }

            let service = state.service
            let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
            let cacheKey = WorkspaceSearchContentCacheKey(
                rootID: current.rootID,
                fileID: current.id,
                standardizedRelativePath: current.standardizedRelativePath
            )
            if case .cachedMetadata = freshnessPolicy,
               let cached = await searchDecodedContentCache.cachedSnapshot(
                   for: cacheKey,
                   invalidationEpoch: epoch
               )
            {
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                retainSliceRebaseSource(
                    content: cached.content,
                    modificationDate: cached.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return FileSearchContentSnapshot(
                    content: cached.content,
                    contentRevision: cached.revision,
                    modificationDate: cached.modificationDate,
                    isFresh: true
                )
            }
            let fingerprint: FileContentFingerprint
            do {
                fingerprint = try await service.contentFingerprint(
                    ofRelativePath: current.standardizedRelativePath,
                    workloadClass: .contentSearch,
                    schedulerOwnerID: searchContentSchedulerOwnerID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return staleSearchContentSnapshot(for: current)
            } catch {
                return staleSearchContentSnapshot(for: current)
            }

            guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                if attempt == 0 { continue }
                return staleSearchContentSnapshot(for: current)
            }

            let schedulerOwnerID = searchContentSchedulerOwnerID
            do {
                let cached = try await searchDecodedContentCache.snapshot(
                    for: cacheKey,
                    fingerprint: fingerprint,
                    invalidationEpoch: epoch
                ) {
                    try await service.loadValidatedContent(
                        ofRelativePath: current.standardizedRelativePath,
                        expectedFingerprint: fingerprint,
                        workloadClass: .contentSearch,
                        schedulerOwnerID: schedulerOwnerID
                    )
                }
                guard let cached else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return staleSearchContentSnapshot(for: current)
                }
                retainSliceRebaseSource(
                    content: cached.content,
                    modificationDate: cached.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return FileSearchContentSnapshot(
                    content: cached.content,
                    contentRevision: cached.revision,
                    modificationDate: cached.modificationDate,
                    isFresh: true
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileContentValidationError.fingerprintChanged {
                if attempt == 0 { continue }
                return staleSearchContentSnapshot(for: current)
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return staleSearchContentSnapshot(for: current)
            } catch {
                return staleSearchContentSnapshot(for: current)
            }
        }
        return staleSearchContentSnapshot(for: expectedRecord)
    }

    func interactiveReadSnapshot(
        for expectedRecord: WorkspaceFileRecord
    ) async throws -> WorkspaceInteractiveReadSnapshot? {
        try await FileSystemService.withContentReadForegroundActivity(kind: .interactiveRead) {
            try await self.interactiveReadSnapshotWithinForegroundActivity(for: expectedRecord)
        }
    }

    internal func interactiveReadSnapshotWithinForegroundActivity(
        for expectedRecord: WorkspaceFileRecord
    ) async throws -> WorkspaceInteractiveReadSnapshot? {
        try await requirePublishedSeededAuthorityFresh(rootID: expectedRecord.rootID)
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard let state = rootStatesByID[expectedRecord.rootID],
                  let current = file(
                      rootID: expectedRecord.rootID,
                      relativePath: expectedRecord.standardizedRelativePath
                  ),
                  current.id == expectedRecord.id
            else {
                return nil
            }

            let service = state.service
            let epoch = searchContentInvalidationEpochsByFileID[current.id] ?? 0
            let cacheKey = WorkspaceInteractiveReadCacheKey(
                rootID: current.rootID,
                rootLifetimeID: state.lifetimeID,
                fileID: current.id,
                standardizedRelativePath: current.standardizedRelativePath
            )
            let fingerprint: FileContentFingerprint
            do {
                fingerprint = try await service.contentFingerprint(
                    ofRelativePath: current.standardizedRelativePath,
                    workloadClass: .interactiveRead,
                    schedulerOwnerID: interactiveReadSchedulerOwnerID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return nil
            } catch {
                return nil
            }

            #if DEBUG
                if let handler = interactiveReadFingerprintDidResolveHandler { await handler() }
            #endif

            guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                if attempt == 0 { continue }
                return nil
            }

            let schedulerOwnerID = interactiveReadSchedulerOwnerID
            do {
                let cached = try await interactiveReadCache.snapshot(
                    for: cacheKey,
                    fingerprint: fingerprint,
                    invalidationEpoch: epoch
                ) {
                    let loaded = try await service.loadValidatedContent(
                        ofRelativePath: current.standardizedRelativePath,
                        expectedFingerprint: fingerprint,
                        workloadClass: .interactiveRead,
                        schedulerOwnerID: schedulerOwnerID
                    )
                    guard let content = loaded.content else { return nil }
                    return await WorkspaceInteractiveReadProcessor.prepareOffActor(content)
                }
                guard let preparedContent = cached.preparedContent else {
                    if attempt == 0 { continue }
                    return nil
                }
                guard searchContentRecordIsCurrent(current, invalidationEpoch: epoch) else {
                    if attempt == 0 { continue }
                    return nil
                }
                retainSliceRebaseSource(
                    content: preparedContent.linesWithEndings.joined(),
                    modificationDate: fingerprint.modificationDate,
                    file: current,
                    rootLifetimeID: state.lifetimeID
                )
                try await requirePublishedSeededAuthorityFresh(rootID: current.rootID)
                return WorkspaceInteractiveReadSnapshot(
                    preparedContent: preparedContent,
                    cacheHit: cached.cacheHit
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ContentReadSchedulerError {
                throw error
            } catch FileContentValidationError.fingerprintChanged {
                if attempt == 0 { continue }
                return nil
            } catch FileSystemError.fileNotFound {
                await pruneCatalogFileIfStillCurrent(current)
                return nil
            } catch {
                return nil
            }
        }
        return nil
    }

    internal func clearSearchDecodedContentCache() async {
        await searchDecodedContentCache.clear()
        await interactiveReadCache.clear()
        clearSliceRebaseSources()
    }

    func readContentPrefix(
        rootID: UUID,
        relativePath: String,
        maximumBytes: Int,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> FileContentPrefix? {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let result = try await state.service.loadContentPrefix(
            ofRelativePath: StandardizedPath.relative(relativePath),
            maximumBytes: maximumBytes,
            workloadClass: workloadClass
        )
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        return result
    }

    /// - Parameter authorityDeadline: An edit's pre-write deadline for its original-file read.
    ///   Expiry at either authority check or during the Git-sync wait throws
    ///   `WorkspaceSeededAuthorityWaitTimeout` before any mutation could have started.
    func readContent(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified,
        authorityDeadline: MCPDomainAdmissionDeadline? = nil
    ) async throws -> String? {
        try await requirePublishedSeededAuthorityFresh(
            rootID: rootID,
            editDeadline: authorityDeadline,
            phase: "before_read"
        )
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let expectedLifetimeID = state.lifetimeID
        let expectedFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let expectedEpoch = expectedFile.map { searchContentInvalidationEpochsByFileID[$0.id] ?? 0 }
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.ReadFile.storeReadContentEntered,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                workloadClass: workloadClass.rawValue,
                rootToken: state.service.diagnosticRootToken.uuidString
            )
        )
        let forwardState = EditFlowPerf.begin(
            EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
            EditFlowPerf.Dimensions(workloadClass: workloadClass.rawValue)
        )
        do {
            let loaded = try await state.service.loadContentSnapshot(
                ofRelativePath: standardizedRelativePath,
                workloadClass: workloadClass
            )
            try await requirePublishedSeededAuthorityFresh(
                rootID: rootID,
                editDeadline: authorityDeadline,
                phase: "after_read"
            )
            if let content = loaded.content,
               let modificationDate = loaded.modificationDate,
               let expectedFile,
               let expectedEpoch,
               searchContentRecordIsCurrent(expectedFile, invalidationEpoch: expectedEpoch)
            {
                retainSliceRebaseSource(
                    content: content,
                    modificationDate: modificationDate,
                    file: expectedFile,
                    rootLifetimeID: expectedLifetimeID
                )
            }
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: "returned", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: "returned",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            return loaded.content
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: error is CancellationError ? "cancelled" : "error", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: error is CancellationError ? "cancelled" : "error",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            throw error
        }
    }

    func readValidatedContentSnapshot(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> ValidatedFileContentSnapshot {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let fingerprint = try await state.service.contentFingerprint(ofRelativePath: standardizedRelativePath)
        let result = try await state.service.loadValidatedContent(
            ofRelativePath: standardizedRelativePath,
            expectedFingerprint: fingerprint,
            workloadClass: workloadClass
        )
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        return result
    }

    func readContentWithDate(
        rootID: UUID,
        relativePath: String,
        workloadClass: ContentReadWorkloadClass = .unspecified
    ) async throws -> (content: String?, modificationDate: Date) {
        try await requirePublishedSeededAuthorityFresh(rootID: rootID)
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let expectedLifetimeID = state.lifetimeID
        let expectedFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let expectedEpoch = expectedFile.map { searchContentInvalidationEpochsByFileID[$0.id] ?? 0 }
        let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        EditFlowPerf.lifecycleEvent(
            EditFlowPerf.Lifecycle.ReadFile.storeReadContentEntered,
            correlation: lifecycleCorrelation,
            EditFlowPerf.Dimensions(
                workloadClass: workloadClass.rawValue,
                rootToken: state.service.diagnosticRootToken.uuidString
            )
        )
        let forwardState = EditFlowPerf.begin(
            EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
            EditFlowPerf.Dimensions(workloadClass: workloadClass.rawValue)
        )
        do {
            let loaded = try await state.service.loadContentWithDate(
                ofRelativePath: standardizedRelativePath,
                workloadClass: workloadClass
            )
            try await requirePublishedSeededAuthorityFresh(rootID: rootID)
            if let content = loaded.content,
               !content.hasPrefix("[File too large: "),
               let expectedFile,
               let expectedEpoch,
               searchContentRecordIsCurrent(expectedFile, invalidationEpoch: expectedEpoch)
            {
                retainSliceRebaseSource(
                    content: content,
                    modificationDate: loaded.modificationDate,
                    file: expectedFile,
                    rootLifetimeID: expectedLifetimeID
                )
            }
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: "returned", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: "returned",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            return loaded
        } catch {
            EditFlowPerf.end(
                EditFlowPerf.Stage.ReadFile.storeReadContentForwardAwait,
                forwardState,
                EditFlowPerf.Dimensions(outcome: error is CancellationError ? "cancelled" : "error", workloadClass: workloadClass.rawValue)
            )
            EditFlowPerf.lifecycleEvent(
                EditFlowPerf.Lifecycle.ReadFile.storeReadContentReturned,
                correlation: lifecycleCorrelation,
                EditFlowPerf.Dimensions(
                    outcome: error is CancellationError ? "cancelled" : "error",
                    workloadClass: workloadClass.rawValue,
                    rootToken: state.service.diagnosticRootToken.uuidString
                )
            )
            throw error
        }
    }

    func fileExistsOnDisk(rootID: UUID, relativePath: String) async throws -> Bool {
        let state = try state(for: rootID)
        return await state.service.fileExistsOnDisk(relativePath: StandardizedPath.relative(relativePath))
    }

    func fileModificationDate(rootID: UUID, relativePath: String) async throws -> Date {
        let state = try state(for: rootID)
        return try await state.service.getFileModificationDate(atRelativePath: StandardizedPath.relative(relativePath))
    }

    func itemModificationDateIfAvailable(rootID: UUID, relativePath: String) async throws -> Date? {
        let state = try state(for: rootID)
        return await state.service.getItemModificationDateIfAvailable(atRelativePath: StandardizedPath.relative(relativePath))
    }

    func refreshIgnoreRules(rootID: UUID) async throws {
        let state = try state(for: rootID)
        try await state.service.refreshIgnoreRules()
    }

    func fullPath(rootID: UUID, relativePath: String) async -> String? {
        guard let state = rootStatesByID[rootID] else { return nil }
        return await state.service.fullPath(forRelativePath: StandardizedPath.relative(relativePath))
    }
}
