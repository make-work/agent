import Foundation
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptShared
import RepoPromptWorkspaceCore

extension WorkspaceFileContextStore {
    @discardableResult
    package func createFile(
        rootID: UUID,
        relativePath: String,
        content: String,
        overwrite: Bool = false,
        validating rootScope: WorkspaceLookupRootScope? = nil
    ) async throws -> WorkspaceFileCatalogMaterializationResult {
        if let rootScope {
            guard rootScopeAvailability(rootScope) == .available,
                  rootsForPathLookup(scope: rootScope).contains(where: { $0.id == rootID })
            else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
        }
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let mutation = beginPathMutation(rootID: rootID, relativePaths: [standardizedRelativePath])
        #if DEBUG
            let postDiskWriteHandler = createFilePostDiskWriteHandlerForTesting
        #endif
        var finishesAfterDrain = false
        defer {
            if !finishesAfterDrain { finishPathMutation(mutation) }
        }
        do {
            try await state.service.createFile(
                atRelativePath: standardizedRelativePath,
                content: content,
                overwrite: overwrite
            )
        } catch is CancellationError {
            finishesAfterDrain = true
            finishPathMutationAfterDrain(
                mutation,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        }
        #if DEBUG
            if let postDiskWriteHandler {
                try await postDiskWriteHandler(rootID, standardizedRelativePath)
            }
        #endif
        return try await materializeCatalogFileAfterDiskWrite(
            rootID: rootID,
            relativePath: standardizedRelativePath
        )
    }

    @discardableResult
    package func editFile(
        rootID: UUID,
        relativePath: String,
        newContent: String,
        expectedOriginalContent: String? = nil
    ) async throws -> WorkspaceFileCatalogMaterializationResult? {
        let state = try state(for: rootID)
        let expectedLifetimeID = state.lifetimeID
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let mutation = beginPathMutation(rootID: rootID, relativePaths: [standardizedRelativePath])
        var finishesAfterDrain = false
        defer {
            if !finishesAfterDrain { finishPathMutation(mutation) }
        }
        let deferredPublicationToken: FileSystemDeferredEditPublicationToken
        do {
            let token = if let expectedOriginalContent {
                try await state.service.editFileIfUnchanged(
                    atRelativePath: standardizedRelativePath,
                    newContent: newContent,
                    expectedOriginalContent: expectedOriginalContent,
                    modificationPublicationPolicy: .deferSyntheticModificationToSuccessfulCaller
                )
            } else {
                try await state.service.editFile(
                    atRelativePath: standardizedRelativePath,
                    newContent: newContent,
                    modificationPublicationPolicy: .deferSyntheticModificationToSuccessfulCaller
                )
            }
            guard let token else {
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed(
                    "store-owned edit completed without a deferred modification publication token"
                )
            }
            deferredPublicationToken = token
        } catch is CancellationError {
            finishesAfterDrain = true
            finishPathMutationAfterDrain(
                mutation,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            pruneCatalogFileMissingOnDisk(
                rootID: rootID,
                relativePath: standardizedRelativePath,
                publishDelta: true
            )
            throw FileSystemError.fileNotFound
        }

        do {
            #if DEBUG
                if let storeEditDeferredPublicationDidRegisterHandler {
                    await storeEditDeferredPublicationDidRegisterHandler(rootID, standardizedRelativePath)
                }
            #endif
            try Task.checkCancellation()
            guard isRootLifetimeCurrent(rootID: rootID, expectedLifetimeID: expectedLifetimeID) else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }

            let result: WorkspaceFileCatalogMaterializationResult?
            let publishedCanonicalModification: Bool
            if let file = file(rootID: rootID, relativePath: standardizedRelativePath) {
                invalidateSearchContent(file)
                publishedCanonicalModification = isDiscoverableFileID(file.id)
                if publishedCanonicalModification {
                    publishAppliedIndexEvent(root: state.root, modifiedFileIDs: [file.id])
                    #if DEBUG
                        WorkspaceApplyEditsRebaseProbeHooks.recordStoreModification(
                            rootID: rootID,
                            fileID: file.id,
                            generation: appliedIndexGenerationsByRootID[rootID] ?? 0
                        )
                    #endif
                }
                result = .materialized(file)
            } else {
                let materialization = try await materializeCatalogFileAfterDiskWrite(
                    rootID: rootID,
                    relativePath: standardizedRelativePath
                )
                result = materialization
                switch materialization {
                case let .materialized(file):
                    publishedCanonicalModification = isDiscoverableFileID(file.id)
                case .ineligible:
                    publishedCanonicalModification = false
                }
            }

            await state.service.resolveDeferredEditPublication(
                deferredPublicationToken,
                resolution: publishedCanonicalModification
                    ? .callerPublishedCanonicalModification
                    : .publishSyntheticFallback
            )
            return result
        } catch {
            await state.service.resolveDeferredEditPublication(
                deferredPublicationToken,
                resolution: .publishSyntheticFallback
            )
            throw error
        }
    }

    package func moveFile(rootID: UUID, from oldRelativePath: String, to newRelativePath: String) async throws {
        let state = try state(for: rootID)
        let oldPath = StandardizedPath.relative(oldRelativePath)
        let newPath = StandardizedPath.relative(newRelativePath)
        let mutation = beginPathMutation(rootID: rootID, relativePaths: [oldPath, newPath])
        var finishesAfterDrain = false
        defer {
            if !finishesAfterDrain { finishPathMutation(mutation) }
        }
        let oldFile = file(rootID: rootID, relativePath: oldPath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        do {
            try await state.service.moveFile(
                atRelativePath: oldPath,
                toRelativePath: newPath
            )
        } catch is CancellationError {
            finishesAfterDrain = true
            finishPathMutationAfterDrain(
                mutation,
                service: state.service,
                relativePaths: [oldPath, newPath]
            )
            throw CancellationError()
        }
        let destinationRegistration = await state.service.beginExplicitlyManagedRegularFileRegistration(relativePath: newPath)
        var pendingRegistrationToken = destinationRegistration.token
        do {
            try Task.checkCancellation()
            guard let currentState = rootStatesByID[rootID],
                  currentState.lifetimeID == state.lifetimeID,
                  currentState.service === state.service
            else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            let destinationManagedOnly: Bool
            switch destinationRegistration.eligibility {
            case .eligible:
                destinationManagedOnly = false
            case .ineligible(.ignored):
                destinationManagedOnly = true
            case let .ineligible(reason):
                throw WorkspaceFileContextStoreError.catalogMaterializationFailed("moved file is not catalog-eligible at destination: \(reason.description)")
            }
            removeFile(relativePath: oldPath, rootID: rootID)
            indexFile(relativePath: newPath, root: state.root, managedOnly: destinationManagedOnly)
            publishAppliedIndexEvent(
                root: state.root,
                upsertedFiles: destinationManagedOnly ? [] : (file(rootID: rootID, relativePath: newPath).map { [$0] } ?? []),
                removedFileIDs: oldFileWasDiscoverable ? (oldFile.map { [$0.id] } ?? []) : [],
                removedFilePaths: oldFileWasDiscoverable ? (oldFile.map { [$0.standardizedRelativePath] } ?? []) : []
            )
            if let token = pendingRegistrationToken {
                _ = await state.service.commitExplicitlyManagedRegularFileRegistration(token)
                pendingRegistrationToken = nil
            }
        } catch {
            if let pendingRegistrationToken {
                _ = await state.service.rollbackExplicitlyManagedRegularFileRegistration(pendingRegistrationToken)
            }
            throw error
        }
    }

    package func deleteFile(rootID: UUID, relativePath: String) async throws {
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let mutation = beginPathMutation(rootID: rootID, relativePaths: [standardizedRelativePath])
        var finishesAfterDrain = false
        defer {
            if !finishesAfterDrain { finishPathMutation(mutation) }
        }
        let oldFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        do {
            try await state.service.deleteFile(atRelativePath: standardizedRelativePath)
        } catch is CancellationError {
            finishesAfterDrain = true
            finishPathMutationAfterDrain(
                mutation,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            if oldFile != nil {
                pruneCatalogFileMissingOnDisk(
                    rootID: rootID,
                    relativePath: standardizedRelativePath,
                    publishDelta: true
                )
            }
            throw FileSystemError.fileNotFound
        }
        removeFile(relativePath: standardizedRelativePath, rootID: rootID)
        if let oldFile, oldFileWasDiscoverable {
            publishAppliedIndexEvent(root: state.root, removedFileIDs: [oldFile.id], removedFilePaths: [oldFile.standardizedRelativePath])
        }
    }

    package func moveItemToTrash(rootID: UUID, relativePath: String) async throws {
        let state = try state(for: rootID)
        let standardizedRelativePath = StandardizedPath.relative(relativePath)
        let oldFile = file(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFileWasDiscoverable = oldFile.map { isDiscoverableFileID($0.id) } ?? false
        let oldFolder = folder(rootID: rootID, relativePath: standardizedRelativePath)
        let oldFolderWasDiscoverable = oldFolder.map { isDiscoverableFolderID($0.id) } ?? false
        let affectedPaths: Set<String> = if oldFolder != nil {
            Set(state.fileIDsByRelativePath.keys.filter {
                $0 == standardizedRelativePath || $0.hasPrefix(standardizedRelativePath + "/")
            })
        } else {
            [standardizedRelativePath]
        }
        let mutation = beginPathMutation(rootID: rootID, relativePaths: affectedPaths)
        var finishesAfterDrain = false
        defer {
            if !finishesAfterDrain { finishPathMutation(mutation) }
        }
        do {
            try await state.service.moveItemToTrash(atRelativePath: standardizedRelativePath)
        } catch is CancellationError {
            finishesAfterDrain = true
            finishPathMutationAfterDrain(
                mutation,
                service: state.service,
                relativePaths: [standardizedRelativePath]
            )
            throw CancellationError()
        } catch FileSystemError.fileNotFound {
            if oldFile != nil || oldFolder != nil {
                pruneCatalogItemMissingOnDisk(
                    rootID: rootID,
                    relativePath: standardizedRelativePath,
                    publishDelta: true
                )
            }
            throw FileSystemError.fileNotFound
        }
        if let oldFile {
            removeFile(relativePath: standardizedRelativePath, rootID: rootID)
            if oldFileWasDiscoverable {
                publishAppliedIndexEvent(root: state.root, removedFileIDs: [oldFile.id], removedFilePaths: [oldFile.standardizedRelativePath])
            }
        } else if let oldFolder {
            let removal = removeFolderTree(relativePath: standardizedRelativePath, rootID: rootID)
            publishAppliedIndexEvent(
                root: state.root,
                removedFileIDs: removal.fileIDs,
                removedFolderIDs: removal.folderIDs.isEmpty && oldFolderWasDiscoverable ? [oldFolder.id] : removal.folderIDs,
                removedFilePaths: removal.filePaths,
                removedFolderPaths: removal.folderPaths.isEmpty && oldFolderWasDiscoverable ? [oldFolder.standardizedRelativePath] : removal.folderPaths
            )
        }
    }
}
