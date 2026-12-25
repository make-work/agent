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

extension WorkspaceFileContextStore {
    package func makeFileTreePresentation(
        selection: StoredSelection,
        request: WorkspaceFileTreePresentationRequest,
        lookupContext: WorkspaceLookupContext,
        profile: PathLocateProfile = .uiAssisted
    ) async -> WorkspaceFileTreePresentation {
        #if DEBUG
            let benchmarkMetricTag = WorkspaceContextStartupInstrumentation.currentBenchmarkMetricTag
            let benchmarkStarted = DispatchTime.now().uptimeNanoseconds
            defer {
                let benchmarkFinished = DispatchTime.now().uptimeNanoseconds
                WorkspaceContextStartupInstrumentation.recordBenchmarkPassiveTree(
                    tag: benchmarkMetricTag,
                    durationMicroseconds: (benchmarkFinished - benchmarkStarted) / 1000
                )
            }
        #endif
        let snapshot = await makeFileTreeSelectionSnapshot(
            selection: request.mode == .none ? StoredSelection() : selection,
            request: request,
            profile: profile
        )
        let rootDisplayNames = await lookupContext.logicalRootDisplayNamesByRootID(store: self)
        let logicalSnapshot = snapshot.logicalized(
            roots: rootRefs(scope: request.rootScope),
            rootDisplayNamesByRootID: rootDisplayNames
        )
        return WorkspaceFileTreePresentation(
            content: WorkspaceFileTreePresentationRenderer.render(logicalSnapshot),
            rootCount: logicalSnapshot.candidateRootCount,
            usesLegend: logicalSnapshot.includeLegend
        )
    }

    package func makeFileTreeSelectionSnapshot(
        selection: StoredSelection,
        request: WorkspaceFileTreeSnapshotRequest,
        profile: PathLocateProfile = .uiAssisted
    ) async -> FileTreeSelectionSnapshot {
        var selectedStoreFileIDs = Set<UUID>()
        for path in selection.selectedPaths {
            if Task.isCancelled { break }
            guard let result = await lookupSelectionPath(path, profile: profile, rootScope: request.rootScope) else { continue }
            if Task.isCancelled { break }
            if let file = result.file {
                selectedStoreFileIDs.insert(file.id)
            }
            if let folder = result.folder,
               let state = rootStatesByID[folder.rootID]
            {
                selectedStoreFileIDs.formUnion(descendantFileIDs(in: folder.id, state: state, checksCancellation: true))
            }
        }
        for (path, _) in selection.slices {
            if Task.isCancelled { break }
            guard let result = await lookupSelectionPath(path, profile: profile, rootScope: request.rootScope),
                  let file = result.file
            else { continue }
            selectedStoreFileIDs.insert(file.id)
        }
        return await makeFileTreeSelectionSnapshot(
            request,
            selectedStoreFileIDs: selectedStoreFileIDs,
            profile: profile
        )
    }

    package func lookupSelectionPaths(_ requests: [WorkspacePathLookupRequest]) async -> [String: WorkspacePathLookupResult] {
        var results: [String: WorkspacePathLookupResult] = [:]
        results.reserveCapacity(requests.count)
        for request in requests {
            guard let result = await lookupSelectionPath(
                request.userPath,
                profile: request.profile,
                rootScope: request.rootScope
            ) else { continue }
            results[request.userPath] = result
        }
        return results
    }

    func lookupSelectionPath(
        _ userPath: String,
        profile: PathLocateProfile,
        rootScope: WorkspaceLookupRootScope
    ) async -> WorkspacePathLookupResult? {
        switch lookupCatalogFileForExplicitRequest(userPath, rootScope: rootScope) {
        case let .matched(file):
            return lookupPath(rootID: file.rootID, relativePath: file.standardizedRelativePath)
        case .ambiguous, .blocked:
            return nil
        case .noCandidate:
            break
        }
        do {
            switch try await materializeExplicitlyRequestedFile(userPath, rootScope: rootScope) {
            case let .materialized(file):
                return lookupPath(rootID: file.rootID, relativePath: file.standardizedRelativePath)
            case .ambiguous, .blocked, .unavailable:
                return nil
            case .noCandidate:
                break
            }
        } catch is CancellationError {
            return nil
        } catch {
            // Selection lookup remains best-effort for ordinary materialization failures.
        }
        if let direct = directAbsoluteLookup(userPath, rootScope: rootScope), isDiscoverableLookupResult(direct) {
            return direct
        }
        if let direct = directUnambiguousRelativeLookup(userPath, rootScope: rootScope), isDiscoverableLookupResult(direct) {
            return direct
        }
        return await lookupPath(userPath, profile: profile, rootScope: rootScope)
    }

    func directAbsoluteLookup(_ userPath: String, rootScope: WorkspaceLookupRootScope) -> WorkspacePathLookupResult? {
        let expanded = (userPath as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        let standardizedPath = StandardizedPath.absolute(expanded)
        guard let root = rootsForPathLookup(scope: rootScope)
            .filter({ candidate in
                standardizedPath == candidate.standardizedFullPath
                    || standardizedPath.hasPrefix(candidate.standardizedFullPath + "/")
            })
            .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count })
        else { return nil }
        let relativePath = relativePath(for: standardizedPath, rootPath: root.standardizedFullPath)
        return lookupPath(rootID: root.id, relativePath: relativePath)
    }

    func directUnambiguousRelativeLookup(_ userPath: String, rootScope: WorkspaceLookupRootScope) -> WorkspacePathLookupResult? {
        let expanded = (userPath as NSString).expandingTildeInPath
        guard !expanded.hasPrefix("/") else { return nil }
        let relativePath = StandardizedPath.relative(expanded)
        guard !relativePath.isEmpty else { return nil }
        let matches = rootsForPathLookup(scope: rootScope).compactMap { root in
            lookupPath(rootID: root.id, relativePath: relativePath)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    func isDiscoverableLookupResult(_ result: WorkspacePathLookupResult) -> Bool {
        if let file = result.file, !isDiscoverableFileID(file.id) { return false }
        if let folder = result.folder, !isDiscoverableFolderID(folder.id) { return false }
        return true
    }

    /// Directory expansion promises a complete result. Only a speculative tree walk can bail out.
    func descendantFileIDs(in folderID: UUID, state: RootState, checksCancellation: Bool = false) -> Set<UUID> {
        if checksCancellation, Task.isCancelled { return [] }
        var fileIDs = Set((state.childFileIDsByFolderID[folderID] ?? []).filter(isDiscoverableFileID))
        for childFolderID in (state.childFolderIDsByFolderID[folderID] ?? []).filter(isDiscoverableFolderID) {
            if checksCancellation, Task.isCancelled { return [] }
            fileIDs.formUnion(descendantFileIDs(in: childFolderID, state: state, checksCancellation: checksCancellation))
        }
        return checksCancellation && Task.isCancelled ? [] : fileIDs
    }

    func makeFileTreeSelectionSnapshot(
        _ request: WorkspaceFileTreeSnapshotRequest,
        selectedStoreFileIDs: Set<UUID>,
        profile: PathLocateProfile
    ) async -> FileTreeSelectionSnapshot {
        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        let trimmedStartPath = request.startPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmedStartPath, !trimmedStartPath.isEmpty else {
            return makeFileTreeSelectionSnapshot(
                request,
                selectedStoreFileIDs: selectedStoreFileIDs,
                startFolder: nil
            )
        }
        let startFolder = await resolveFileTreeStartFolder(
            trimmedStartPath,
            request: request,
            profile: profile
        )
        return makeFileTreeSelectionSnapshot(
            request,
            selectedStoreFileIDs: selectedStoreFileIDs,
            startFolder: startFolder
        )
    }

    func resolveFileTreeStartFolder(
        _ trimmedStartPath: String,
        request: WorkspaceFileTreeSnapshotRequest,
        profile: PathLocateProfile
    ) async -> WorkspaceFolderRecord? {
        let roots = rootRefs(scope: request.rootScope)
        let resolution = await resolveFolderInput(
            trimmedStartPath,
            rootScope: request.rootScope,
            profile: profile,
            rootRefs: roots,
            validateIssue: true,
            allowGeneralLookupFallback: false
        )
        return resolution.folder
    }

    func makeFileTreeSelectionSnapshot(
        _ request: WorkspaceFileTreeSnapshotRequest,
        selectedStoreFileIDs: Set<UUID>,
        startFolder: WorkspaceFolderRecord?
    ) -> FileTreeSelectionSnapshot {
        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        let selectedFileIDs = selectedStoreFileIDs
        let explicitlyIncludedManagedOnlyFileIDs = request.mode == .selected
            ? Set(selectedFileIDs.filter { managedOnlyFileIDs.contains($0) })
            : []
        let explicitlyIncludedManagedOnlyFolderIDs = managedOnlyAncestorFolderIDs(for: explicitlyIncludedManagedOnlyFileIDs)
        // Mirror WorkspaceFileTreePresentationRenderer.render so roots that the renderer
        // will immediately discard are never walked or sorted on the store actor.
        let shouldFilterRootsToSelection = request.onlyIncludeRootsWithSelectedFiles
            && (request.mode != .full || !selectedFileIDs.isEmpty)
        let selectedOnlyBranchPrune = request.mode == .selected
        let includedSelectedAncestorFolderIDs: Set<UUID> = if shouldFilterRootsToSelection || selectedOnlyBranchPrune {
            selectedAncestorFolderIDs(
                for: selectedFileIDs,
                explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs
            )
        } else {
            []
        }
        let allowedFolderIDs: Set<UUID>? = selectedOnlyBranchPrune ? includedSelectedAncestorFolderIDs : nil
        let allowedFileIDs: Set<UUID>? = selectedOnlyBranchPrune ? selectedFileIDs : nil
        let candidateRootCount: Int
        let roots: [FileTreeFolderSnapshot]
        if let startFolder,
           let state = rootStatesByID[startFolder.rootID],
           let root = rootStatesByID[startFolder.rootID]?.root
        {
            candidateRootCount = 1
            if request.mode == .none || (shouldFilterRootsToSelection && !includedSelectedAncestorFolderIDs.contains(startFolder.id)) {
                roots = []
            } else {
                var visited = Set<UUID>()
                roots = makeFileTreeFolderSnapshot(
                    startFolder,
                    rootStandardizedPath: root.standardizedFullPath,
                    state: state,
                    visited: &visited,
                    explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                    explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs,
                    allowedFolderIDs: allowedFolderIDs,
                    allowedFileIDs: allowedFileIDs
                ).map { [$0] } ?? []
            }
        } else if request.startPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            candidateRootCount = 0
            roots = []
        } else {
            let candidateRoots: [(root: WorkspaceRootRecord, state: RootState, folder: WorkspaceFolderRecord)] =
                rootsForPathLookup(scope: request.rootScope).compactMap { root in
                    guard let state = rootStatesByID[root.id],
                          let rootFolderID = state.folderIDsByRelativePath[""],
                          let rootFolder = foldersByID[rootFolderID]
                    else { return nil }
                    return (root, state, rootFolder)
                }
            candidateRootCount = candidateRoots.count
            if request.mode == .none {
                roots = []
            } else {
                var builtRoots: [FileTreeFolderSnapshot] = []
                builtRoots.reserveCapacity(candidateRoots.count)
                for candidate in candidateRoots {
                    if Task.isCancelled { break }
                    if shouldFilterRootsToSelection, !includedSelectedAncestorFolderIDs.contains(candidate.folder.id) {
                        continue
                    }
                    var visited = Set<UUID>()
                    if let snapshot = makeFileTreeFolderSnapshot(
                        candidate.folder,
                        rootStandardizedPath: candidate.root.standardizedFullPath,
                        state: candidate.state,
                        visited: &visited,
                        explicitlyIncludedManagedOnlyFileIDs: explicitlyIncludedManagedOnlyFileIDs,
                        explicitlyIncludedManagedOnlyFolderIDs: explicitlyIncludedManagedOnlyFolderIDs,
                        allowedFolderIDs: allowedFolderIDs,
                        allowedFileIDs: allowedFileIDs
                    ) {
                        builtRoots.append(snapshot)
                    }
                }
                roots = builtRoots
            }
        }

        if Task.isCancelled { return cancelledFileTreeSnapshot(for: request) }
        return FileTreeSelectionSnapshot(
            roots: roots,
            selectedFileIDs: selectedFileIDs,
            mode: request.mode.rawValue,
            showFullPaths: request.filePathDisplay == .full,
            onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
            includeLegend: request.includeLegend,
            maxDepth: request.maxDepth,
            candidateRootCount: candidateRootCount
        )
    }

    private func cancelledFileTreeSnapshot(for request: WorkspaceFileTreeSnapshotRequest) -> FileTreeSelectionSnapshot {
        FileTreeSelectionSnapshot(
            roots: [],
            selectedFileIDs: [],
            mode: request.mode.rawValue,
            showFullPaths: request.filePathDisplay == .full,
            onlyIncludeRootsWithSelectedFiles: request.onlyIncludeRootsWithSelectedFiles,
            includeLegend: request.includeLegend,
            maxDepth: request.maxDepth,
            candidateRootCount: 0
        )
    }

    private func selectedAncestorFolderIDs(
        for selectedFileIDs: Set<UUID>,
        explicitlyIncludedManagedOnlyFileIDs: Set<UUID>,
        explicitlyIncludedManagedOnlyFolderIDs: Set<UUID>
    ) -> Set<UUID> {
        guard !selectedFileIDs.isEmpty else { return [] }
        var ancestorFolderIDs = Set<UUID>()
        for fileID in selectedFileIDs {
            if Task.isCancelled { return [] }
            guard isDiscoverableFileID(fileID) || explicitlyIncludedManagedOnlyFileIDs.contains(fileID),
                  let file = filesByID[fileID]
            else { continue }
            var currentFolderID = file.parentFolderID
            var seen = Set<UUID>()
            while let folderID = currentFolderID, seen.insert(folderID).inserted {
                guard isDiscoverableFolderID(folderID) || explicitlyIncludedManagedOnlyFolderIDs.contains(folderID) else {
                    break
                }
                ancestorFolderIDs.insert(folderID)
                currentFolderID = foldersByID[folderID]?.parentFolderID
            }
        }
        return ancestorFolderIDs
    }
}
