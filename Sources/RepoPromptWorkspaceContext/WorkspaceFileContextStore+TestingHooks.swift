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
    #if DEBUG
        /// A released subscriber leaves through `onTermination`, so this returns to zero.
        func appliedIndexContinuationCountForTesting() -> Int {
            appliedIndexContinuations.count
        }

        func resetFilesInRootRequestCountForTesting() {
            filesInRootRequestCountForTesting = 0
        }

        func fileEnumerationRequestCountForTesting() -> Int {
            filesInRootRequestCountForTesting
        }

        func resetFileTreeFolderSnapshotVisitCountForTesting() {
            fileTreeFolderSnapshotVisitCountForTesting = 0
        }

        func fileTreeFolderSnapshotVisitCountValueForTesting() -> Int {
            fileTreeFolderSnapshotVisitCountForTesting
        }

        func resetAppliedIndexRecordLookupDiagnosticsForTesting() {
            appliedIndexRecordLookupRequestCountForTesting = 0
            appliedIndexRecordLookupRequestedRecordCountForTesting = 0
            appliedIndexRootSnapshotRequestCountForTesting = 0
        }

        func appliedIndexRecordLookupDiagnosticsForTesting() -> (
            lookupRequests: Int,
            requestedRecords: Int,
            rootSnapshots: Int
        ) {
            (
                lookupRequests: appliedIndexRecordLookupRequestCountForTesting,
                requestedRecords: appliedIndexRecordLookupRequestedRecordCountForTesting,
                rootSnapshots: appliedIndexRootSnapshotRequestCountForTesting
            )
        }

        func setRootLoadWillStartHandler(_ handler: (@Sendable (String) async -> Void)?) {
            rootLoadWillStartHandler = handler
        }

        func setRootLoadWillReturnHandlerForTesting(_ handler: (@Sendable (String, UUID) async -> Void)?) {
            rootLoadWillReturnHandlerForTesting = handler
        }

        func setRootLoadWaiterDidEnterHandlerForTesting(_ handler: (@Sendable (String, Bool) -> Void)?) {
            rootLoadWaiterDidEnterHandlerForTesting = handler
        }

        func setObserveRepositoryExcludesWillBeginHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            observeRepositoryExcludesWillBeginHandlerForTesting = handler
        }

        /// Lifetime fixtures must join this task before dropping the store's final owner.
        func setRootLoadCleanupTaskDidLaunchHandlerForTesting(
            _ handler: (@Sendable (Task<Void, Never>) -> Void)?
        ) {
            rootLoadCleanupTaskDidLaunchHandlerForTesting = handler
        }

        func setRootLoadSettlementHandlerForTesting(
            _ handler: (@Sendable (String, RootLoadSettlementPhase) async -> Void)?
        ) {
            rootLoadSettlementHandlerForTesting = handler
        }

        func setSessionWorktreeDrainDidEnterLoadFlightWaitHandler(
            _ handler: (@Sendable () -> Void)?
        ) {
            sessionWorktreeDrainDidEnterLoadFlightWaitHandler = handler
        }

        func sessionWorktreeDrainLoadFlightWaiterCountForTesting() -> Int {
            sessionWorktreeDrainLoadFlightWaiterCount
        }

        func setRootLoadDidJoinInFlightHandler(_ handler: (@Sendable (String) async -> Void)?) {
            rootLoadDidJoinInFlightHandler = handler
        }

        func setRootUnloadDidDetachHandler(_ handler: (@Sendable ([String]) async -> Void)?) {
            rootUnloadDidDetachHandler = handler
        }

        func setContextBuilderSelectionCandidateEligibilityDidResolveHandler(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            contextBuilderSelectionCandidateEligibilityDidResolveHandler = handler
        }

        func setContextBuilderSelectionCandidateDidRegisterHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            contextBuilderSelectionCandidateDidRegisterHandler = handler
        }

        func setInteractiveReadFingerprintDidResolveHandlerForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) {
            interactiveReadFingerprintDidResolveHandler = handler
        }

        func setExplicitMaterializationDidAcquireRootMutationTokenHandlerForTesting(
            _ handler: (@Sendable (FileSystemService) async -> Void)?
        ) {
            explicitMaterializationDidAcquireRootMutationTokenHandler = handler
        }

        func setRootLifetimeTokenWillRevokeHandlerForTesting(
            _ handler: (@Sendable (UUID, Bool) -> Void)?
        ) {
            rootLifetimeTokenWillRevokeHandlerForTesting = handler
        }

        func replaceRootLifetimeForTesting(rootID: UUID) throws {
            guard let state = rootStatesByID[rootID] else {
                throw WorkspaceFileContextStoreError.rootNotLoaded(rootID)
            }
            rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: rootID)?.revoke()
            rootStatesByID[rootID] = RootState(
                lifetimeID: UUID(),
                root: state.root,
                service: state.service,
                folderIDsByRelativePath: state.folderIDsByRelativePath,
                fileIDsByRelativePath: state.fileIDsByRelativePath,
                childFolderIDsByFolderID: state.childFolderIDsByFolderID,
                childFileIDsByFolderID: state.childFileIDsByFolderID,
                fileExtensionCounts: state.fileExtensionCounts
            )
        }

        func contentReadSchedulerOwnerIDsForTesting() -> (search: UUID, interactive: UUID) {
            (searchContentSchedulerOwnerID, interactiveReadSchedulerOwnerID)
        }

        func setContentPhysicalReadHandlerForTesting(
            rootID: UUID,
            _ handler: (@Sendable () throws -> Void)?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setContentPhysicalReadHandlerForTesting(handler)
        }

        func setPublishedGitArtifactIngressDidRegisterHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            publishedGitArtifactIngressDidRegisterHandler = handler
        }

        func setPostWriteCatalogRegistrationDidBeginHandler(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            postWriteCatalogRegistrationDidBeginHandler = handler
        }

        func setWatcherSinkWillApplyHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            watcherSinkWillApplyHandler = handler
        }

        func setPublisherIngressWillWaitHandler(_ handler: (@Sendable (Set<UUID>) async -> Void)?) {
            publisherIngressWillWaitHandler = handler
        }

        func setWatcherPublisherIngressDidOpenHandler(_ handler: (@Sendable (UUID, UUID) async -> Void)?) {
            watcherPublisherIngressDidOpenHandler = handler
        }

        func setWatcherInfrastructureDidJoinFlightHandler(_ handler: (@Sendable (UUID, UUID) async -> Void)?) {
            watcherInfrastructureDidJoinFlightHandler = handler
        }

        func watcherInfrastructureFlightCountForTesting(rootID: UUID) -> Int {
            watcherInfrastructureFlightsByKey.keys.count(where: { $0.rootID == rootID })
        }

        func setWatcherServiceStateWillReconcileHandler(_ handler: (@Sendable (UUID, Bool) async -> Void)?) {
            watcherServiceStateWillReconcileHandler = handler
        }

        func setWatcherStopWillBeginHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            watcherStopWillBeginHandler = handler
        }

        func setWrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler = handler
        }

        func setPostWriteCatalogRegistrationDidReturnHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            postWriteCatalogRegistrationDidReturnHandler = handler
        }

        func setWrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandlerForTesting(
            _ handler: (@Sendable (UUID) async -> Void)?
        ) {
            wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler = handler
        }

        func setRootUnloadTerminationDidCompleteHandler(
            _ handler: (@Sendable (WorkspaceRootUnloadTerminationDiagnostics) async -> Void)?
        ) {
            rootUnloadTerminationDidCompleteHandler = handler
        }

        func setAppliedIngressDidCaptureWatermarksHandler(_ handler: (@Sendable ([UUID: UInt64]) async -> Void)?) {
            appliedIngressDidCaptureWatermarksHandler = handler
        }

        func setScopedIngressBarrierWillFlushHandler(_ handler: (@Sendable (UUID) async -> Void)?) {
            scopedIngressBarrierWillFlushHandler = handler
        }

        func setExactFileCandidateProbeGateForTesting(
            purpose: ExactFileCandidatePurpose,
            rootID: UUID,
            serialPosition: Int,
            wait: @escaping @Sendable () async -> Void
        ) {
            exactFileGateForTesting = ExactFileGateForTesting(
                target: .candidateProbe(
                    purpose: purpose,
                    rootID: rootID,
                    serialPosition: serialPosition
                ),
                wait: wait
            )
        }

        func setExactFileSuspensionGateForTesting(
            point: ExactFileSuspensionPoint,
            rootID: UUID,
            wait: @escaping @Sendable () async -> Void
        ) {
            exactFileGateForTesting = ExactFileGateForTesting(
                target: .suspension(point: point, rootID: rootID),
                wait: wait
            )
        }

        func clearExactFileCandidateProbeGateForTesting() {
            exactFileGateForTesting = nil
        }

        func replaceRootLifetimeAndServiceKeepingCatalogForTesting(
            rootID: UUID,
            service: FileSystemService
        ) -> UUID? {
            guard let state = rootStatesByID[rootID] else { return nil }
            let replacementLifetimeID = UUID()
            rootLifetimeTokensByID.updateValue(WorkspaceContextRootLifetimeToken(), forKey: rootID)?.revoke()
            rootStatesByID[rootID] = RootState(
                lifetimeID: replacementLifetimeID,
                root: state.root,
                service: service,
                folderIDsByRelativePath: state.folderIDsByRelativePath,
                fileIDsByRelativePath: state.fileIDsByRelativePath,
                childFolderIDsByFolderID: state.childFolderIDsByFolderID,
                childFileIDsByFolderID: state.childFileIDsByFolderID,
                fileExtensionCounts: state.fileExtensionCounts
            )
            return replacementLifetimeID
        }

        func pathMutationTokenCountForTesting(rootID: UUID, relativePath: String) -> Int {
            let path = StandardizedPath.relative(relativePath)
            return pathMutationTokensByID.values.count { token in
                token.rootEpoch.rootID == rootID && token.standardizedRelativePaths.contains(path)
            }
        }

        func rootMutationTokenIsHeldForTesting(rootID: UUID) -> Bool {
            rootMutationTokensByRootEpoch.keys.contains { $0.rootID == rootID }
        }

        /// Root mutations waiting for their turn, behind another root mutation or a path mutation.
        func rootMutationWaiterCountForTesting(rootID: UUID) -> Int {
            [rootMutationWaitersByRootEpoch, pathMutationWaitersByRootEpoch].reduce(0) { count, waiters in
                count + waiters.filter { $0.key.rootID == rootID }.values.reduce(0) { $0 + $1.count }
            }
        }

        /// Runs `body` holding the root token. Returns false when the token was not granted.
        func withRootMutationTokenForTesting(
            rootID: UUID,
            _ body: @Sendable () async -> Void
        ) async -> Bool {
            guard let token = await beginRootMutation(rootID: rootID) else { return false }
            await body()
            finishRootMutation(token)
            return true
        }

        func awaitExactFileSuspensionGateForTesting(
            point: ExactFileSuspensionPoint,
            rootID: UUID
        ) async {
            guard let gate = exactFileGateForTesting,
                  case let .suspension(gatePoint, gateRootID) = gate.target,
                  gatePoint == point,
                  gateRootID == rootID
            else { return }
            await gate.wait()
        }

        func setWatcherActivationFailureForNewServicesForTesting(
            _ failurePoint: FileSystemService.WatcherActivationFailurePoint?
        ) {
            watcherActivationFailurePointForNewServicesForTesting = failurePoint
        }

        func setSeededShardPreparationFailureForTesting(_ enabled: Bool) {
            seededShardPreparationShouldFailForTesting = enabled
        }

        func setPendingSeededRootDidBecomeReadyHandler(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            pendingSeededRootDidBecomeReadyHandler = handler
        }

        func setPendingSeededRootDidActivateHandler(
            _ handler: (@Sendable (String) async -> Void)?
        ) {
            pendingSeededRootDidActivateHandler = handler
        }

        func setSeededPublicationActivationFailureForTesting(_ shouldFail: Bool) {
            seededPublicationActivationShouldFailForTesting = shouldFail
        }

        func handleSeededAuthorityInvalidationForTesting(
            _ event: GitWorkspaceAuthorityInvalidationEvent
        ) {
            handleSeededAuthorityInvalidation(event)
        }

        func publishedSeededAuthoritySnapshotForTesting(
            rootID: UUID
        ) -> PublishedSeededAuthorityDebugSnapshot? {
            guard let state = publishedSeededAuthorityStatesByRootID[rootID] else { return nil }
            return PublishedSeededAuthorityDebugSnapshot(
                epoch: state.epoch,
                isBlocked: state.isBlocked,
                activeMutationDepth: state.activeMutationDepth,
                isReconciling: state.isReconciling,
                reconciliationFailed: state.reconciliationFailed,
                waiterCount: publishedSeededAuthorityWaitersByRootID[rootID]?.count ?? 0,
                fullCrawlCount: publishedSeededAuthorityFullCrawlCountsByRootID[rootID] ?? 0
            )
        }

        func publishedSeededAuthorityIsCurrentForTesting(rootID: UUID) -> Bool {
            publishedSeededAuthorityIsQueryable(rootID: rootID)
        }

        func publishedSeededAuthorityRepositoryKeyForTesting(rootID: UUID) -> GitWorkspaceAuthorityRepositoryKey? {
            publishedSeededAuthorityFencesByRootID[rootID]?.repositoryKey
        }

        func waitForPublishedSeededAuthorityReconciliationForTesting(rootID: UUID) async {
            while let task = seededAuthorityReconciliationTasksByRootID[rootID] {
                await task.value
            }
        }

        func waitForPublishedSeededAuthorityWaiterForTesting(rootID: UUID) async {
            while publishedSeededAuthorityWaitersByRootID[rootID]?.isEmpty != false {
                await Task.yield()
            }
        }

        func waitForPublishedSeededAuthorityMutationDepthForTesting(
            rootID: UUID,
            atLeast expectedDepth: Int
        ) async {
            while (publishedSeededAuthorityStatesByRootID[rootID]?.activeMutationDepth ?? 0) < expectedDepth {
                await Task.yield()
            }
        }

        func scopedIngressBarrierStatsForTesting(rootID: UUID) -> ScopedIngressBarrierStats {
            ScopedIngressBarrierStats(
                launchCount: scopedIngressBarrierLaunchCountsByRootID[rootID] ?? 0,
                joinCount: scopedIngressBarrierJoinCountsByRootID[rootID] ?? 0,
                successorCount: scopedIngressBarrierSuccessorCountsByRootID[rootID] ?? 0,
                coalescedSuccessorCount: scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID] ?? 0,
                noopCount: scopedIngressBarrierNoopCountsByRootID[rootID] ?? 0
            )
        }

        func scopedIngressBarrierFlightCountForTesting() -> Int {
            scopedIngressBarrierFlightStatesByRootID.values.reduce(0) { count, state in
                count + (state.active == nil ? 0 : 1) + (state.pending == nil ? 0 : 1)
            }
        }

        func resetScopedIngressBarrierDiagnosticsForTesting(rootID: UUID) {
            scopedIngressBarrierLaunchCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierJoinCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierSuccessorCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierCoalescedSuccessorCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierCompletionCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierNoopCountsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierTotalWaitMillisecondsByRootID.removeValue(forKey: rootID)
            scopedIngressBarrierMaxWaitMillisecondsByRootID.removeValue(forKey: rootID)
            lastCompletedScopedIngressBarrierByRootID.removeValue(forKey: rootID)
            completedScopedIngressBarrierCutsByRootID.removeValue(forKey: rootID)
        }

        func fileSystemServiceForTesting(rootID: UUID) -> FileSystemService? {
            rootStatesByID[rootID]?.service
        }

        package func debugApplyEditsRebaseProbePathSnapshot(
            fullPath rawFullPath: String,
            rootScope: WorkspaceLookupRootScope
        ) -> ApplyEditsRebaseProbePathSnapshot? {
            let fullPath = StandardizedPath.absolute(rawFullPath)
            guard let root = rootsForPathLookup(scope: rootScope)
                .filter({ StandardizedPath.isDescendant(fullPath, of: $0.standardizedFullPath) })
                .max(by: { $0.standardizedFullPath.count < $1.standardizedFullPath.count }),
                let state = rootStatesByID[root.id]
            else { return nil }
            let relativePath = URL(fileURLWithPath: fullPath)
                .relativePath(from: URL(fileURLWithPath: root.standardizedFullPath))
            guard let file = file(rootID: root.id, relativePath: relativePath),
                  file.standardizedFullPath == fullPath
            else { return nil }
            return ApplyEditsRebaseProbePathSnapshot(
                rootID: root.id,
                rootLifetimeID: state.lifetimeID,
                rootToken: state.service.diagnosticRootToken,
                rootPath: root.standardizedFullPath,
                fileID: file.id,
                fullPath: file.standardizedFullPath,
                relativePath: file.standardizedRelativePath,
                isSessionWorktree: root.kind == .sessionWorktree,
                producedAppliedIndexGeneration: appliedIndexGenerationsByRootID[root.id] ?? 0
            )
        }

        package func readSearchRootDiagnosticsSnapshot(
            recentPublicationLimit: Int = 8
        ) async -> [ReadSearchRootDiagnosticsSnapshot] {
            let requestedLimit = min(max(0, recentPublicationLimit), Self.publicationInvalidationSampleLimit)
            var snapshots: [ReadSearchRootDiagnosticsSnapshot] = []
            snapshots.reserveCapacity(rootLoadOrder.count)
            for rootID in rootLoadOrder {
                guard let state = rootStatesByID[rootID] else { continue }
                let history = publicationInvalidationHistoryByRootID[rootID] ?? PublicationInvalidationHistoryState()
                let freshness = await state.service.freshnessWorkDiagnosticsSnapshot()
                let watcherActive = await state.service.isWatchingForChangesForTesting()
                snapshots.append(ReadSearchRootDiagnosticsSnapshot(
                    rootID: rootID,
                    rootToken: state.service.diagnosticRootToken,
                    rootPath: state.root.standardizedFullPath,
                    rootKind: Self.rootKindDiagnosticLabel(state.root.kind),
                    crawlCount: rootCrawlCountsByRootID[rootID] ?? 0,
                    watcherActive: watcherActive,
                    explicitWatcherDemand: explicitWatcherDemandRootIDs.contains(rootID),
                    sessionWorktreeOwnerCount: sessionWorktreeOwnerCount(rootID: rootID, lifetimeID: state.lifetimeID),
                    ingress: publisherIngressCoordinator.debugSnapshot(rootID: rootID),
                    barrier: scopedIngressBarrierDebugSnapshot(rootID: rootID),
                    freshness: freshness,
                    invalidation: PublicationInvalidationHistoryDebugSnapshot(
                        retainedSampleLimit: Self.publicationInvalidationSampleLimit,
                        totalObservedPublicationCount: history.totalObservedPublicationCount,
                        droppedPublicationSampleCount: max(0, history.totalObservedPublicationCount - history.samples.count),
                        samples: requestedLimit == 0 ? [] : Array(history.samples.suffix(requestedLimit))
                    ),
                    producedAppliedIndexGeneration: appliedIndexGenerationsByRootID[rootID] ?? 0
                ))
            }
            return snapshots
        }

        package func storeWorkDiagnosticsSnapshot() -> StoreWorkDiagnosticsSnapshot {
            StoreWorkDiagnosticsSnapshot(
                invalidations: catalogInvalidationHistory,
                catalogRebuild: CatalogRebuildDebugSnapshot(
                    rebuildCount: catalogRebuildCount,
                    filterMicroseconds: catalogRebuildFilterMicroseconds,
                    sortMicroseconds: catalogRebuildSortMicroseconds,
                    fileSortMicroseconds: catalogRebuildFileSortMicroseconds,
                    folderSortMicroseconds: catalogRebuildFolderSortMicroseconds,
                    sortResidualMicroseconds: catalogRebuildSortResidualMicroseconds,
                    sortReconciliationDeltaMicroseconds: catalogRebuildSortReconciliationDeltaMicroseconds,
                    sortInvocationCount: catalogRebuildSortInvocationCount,
                    sortFileInputCount: catalogRebuildSortFileInputCount,
                    sortFolderInputCount: catalogRebuildSortFolderInputCount,
                    materializationMicroseconds: catalogRebuildMaterializationMicroseconds,
                    pathIndexKeyMicroseconds: catalogRebuildPathIndexKeyMicroseconds,
                    pathIndexConstructionMicroseconds: catalogRebuildPathIndexConstructionMicroseconds,
                    compositionCacheResidualMicroseconds: catalogRebuildCompositionCacheResidualMicroseconds,
                    totalMicroseconds: catalogRebuildTotalMicroseconds,
                    lastFileCount: catalogRebuildLastFileCount,
                    lastRootCount: catalogRebuildLastRootCount
                ),
                rootCatalogShards: rootCatalogShardDebugSnapshot()
            )
        }

        func recordCatalogInvalidation(
            reasons: Set<CatalogInvalidationReason>,
            affectedRootIDs: Set<UUID>,
            affectedRootKinds: Set<WorkspaceRootKind>,
            evictedScopes: [WorkspaceLookupRootScope]
        ) {
            nextCatalogInvalidationSequence &+= 1
            catalogInvalidationHistory.append(CatalogInvalidationDebugEvent(
                sequence: nextCatalogInvalidationSequence,
                reasons: reasons.map(\.rawValue).sorted(),
                affectedRootIDs: affectedRootIDs.sorted { $0.uuidString < $1.uuidString },
                affectedRootKinds: affectedRootKinds.map(Self.rootKindDiagnosticLabel).sorted(),
                evictedScopes: evictedScopes.map(Self.scopeDiagnosticLabel).sorted()
            ))
            if catalogInvalidationHistory.count > 64 {
                catalogInvalidationHistory.removeFirst(catalogInvalidationHistory.count - 64)
            }
        }

        func recordCatalogRebuild(
            filterMicroseconds: UInt64,
            sortMicroseconds: UInt64,
            fileSortMicroseconds: UInt64,
            folderSortMicroseconds: UInt64,
            sortResidualMicroseconds: UInt64,
            sortReconciliationDeltaMicroseconds: Int64,
            sortInvocationCount: Int,
            sortFileInputCount: Int,
            sortFolderInputCount: Int,
            materializationMicroseconds: UInt64,
            pathIndexKeyMicroseconds: UInt64,
            pathIndexConstructionMicroseconds: UInt64,
            compositionCacheResidualMicroseconds: UInt64,
            totalMicroseconds: UInt64,
            fileCount: Int,
            rootCount: Int
        ) {
            catalogRebuildCount += 1
            catalogRebuildFilterMicroseconds &+= filterMicroseconds
            catalogRebuildSortMicroseconds &+= sortMicroseconds
            catalogRebuildFileSortMicroseconds &+= fileSortMicroseconds
            catalogRebuildFolderSortMicroseconds &+= folderSortMicroseconds
            catalogRebuildSortResidualMicroseconds &+= sortResidualMicroseconds
            catalogRebuildSortReconciliationDeltaMicroseconds += sortReconciliationDeltaMicroseconds
            catalogRebuildSortInvocationCount += sortInvocationCount
            catalogRebuildSortFileInputCount += sortFileInputCount
            catalogRebuildSortFolderInputCount += sortFolderInputCount
            catalogRebuildMaterializationMicroseconds &+= materializationMicroseconds
            catalogRebuildPathIndexKeyMicroseconds &+= pathIndexKeyMicroseconds
            catalogRebuildPathIndexConstructionMicroseconds &+= pathIndexConstructionMicroseconds
            catalogRebuildCompositionCacheResidualMicroseconds &+= compositionCacheResidualMicroseconds
            catalogRebuildTotalMicroseconds &+= totalMicroseconds
            catalogRebuildLastFileCount = fileCount
            catalogRebuildLastRootCount = rootCount
        }

        func rootCatalogShardDebugSnapshot() -> RootCatalogShardDebugSnapshot {
            var trackedRootIDs = Set(rootStatesByID.keys)
            trackedRootIDs.formUnion(publishedRootCatalogShardsByRootID.keys)
            trackedRootIDs.formUnion(rootCatalogShardWeakReferencesByRootID.keys)

            let staleDiagnosticRootIDs = Set(rootCatalogShardBuildCountsByRootID.keys).subtracting(trackedRootIDs)
            for rootID in staleDiagnosticRootIDs {
                rootCatalogShardBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFullPathIndexBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardOverlayPathIndexBuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardPatchCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardAuthoritativeRebuildCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackReasonCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardFallbackLifetimeIDsByRootID.removeValue(forKey: rootID)
                rootCatalogShardBackstopCountsByRootID.removeValue(forKey: rootID)
                rootCatalogShardMaxLiveGenerationCountsByRootID.removeValue(forKey: rootID)
            }

            let roots = trackedRootIDs.sorted { $0.uuidString < $1.uuidString }.map { rootID in
                let liveShards = liveRootCatalogShards(rootID: rootID)
                let publishedShard = publishedRootCatalogShardsByRootID[rootID]
                let liveGenerations = liveShards.map(\.key.topologyGeneration).sorted()
                let retainedGenerations = liveShards.compactMap { shard -> UInt64? in
                    guard let publishedShard else { return shard.key.topologyGeneration }
                    return shard === publishedShard ? nil : shard.key.topologyGeneration
                }.sorted()
                let maxLiveCount = max(
                    rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] ?? 0,
                    liveShards.count
                )
                rootCatalogShardMaxLiveGenerationCountsByRootID[rootID] = maxLiveCount
                let lifetimeID = publishedShard?.key.lifetimeID
                    ?? rootCatalogShardDeltaStatesByRootID[rootID]?.lifetimeID
                    ?? rootStatesByID[rootID]?.lifetimeID
                    ?? rootCatalogShardFallbackLifetimeIDsByRootID[rootID]
                    ?? liveShards.first?.key.lifetimeID
                if let lifetimeID {
                    resetRootCatalogShardFallbackDiagnosticsIfLifetimeChanged(
                        rootID: rootID,
                        lifetimeID: lifetimeID
                    )
                }
                return RootCatalogShardGenerationDebugSnapshot(
                    rootID: rootID,
                    lifetimeID: lifetimeID,
                    publishedTopologyGeneration: publishedShard?.key.topologyGeneration,
                    liveTopologyGenerations: liveGenerations,
                    retainedTopologyGenerations: retainedGenerations,
                    buildCount: rootCatalogShardBuildCountsByRootID[rootID] ?? 0,
                    pathIndexBuildCount: rootCatalogShardFullPathIndexBuildCountsByRootID[rootID] ?? 0,
                    overlayPathIndexBuildCount: rootCatalogShardOverlayPathIndexBuildCountsByRootID[rootID] ?? 0,
                    patchCount: rootCatalogShardPatchCountsByRootID[rootID] ?? 0,
                    authoritativeRebuildCount: rootCatalogShardAuthoritativeRebuildCountsByRootID[rootID] ?? 0,
                    fallbackCount: rootCatalogShardFallbackCountsByRootID[rootID] ?? 0,
                    fallbackReasonCounts: rootCatalogShardFallbackReasonCountsByRootID[rootID] ?? [:],
                    lastAppliedIndexGeneration: rootCatalogShardDeltaStatesByRootID[rootID]?.lastAppliedIndexGeneration,
                    deltaStateDirty: rootCatalogShardDeltaStatesByRootID[rootID]?.isDirty ?? false,
                    backstopCount: rootCatalogShardBackstopCountsByRootID[rootID] ?? 0,
                    maxLiveGenerationCount: maxLiveCount
                )
            }
            return RootCatalogShardDebugSnapshot(
                liveGenerationCapPerRoot: Self.maxLiveRootCatalogShardGenerationsPerRoot,
                maxPatchLogicalMutationCount: Self.maxRootCatalogShardPatchLogicalMutationCount,
                publishedShardCount: publishedRootCatalogShardsByRootID.count,
                totalBuildCount: rootCatalogShardBuildCountsByRootID.values.reduce(0, +),
                totalBackstopCount: rootCatalogShardBackstopCountsByRootID.values.reduce(0, +),
                singleShardCompositionReuseCount: rootCatalogShardSingleShardCompositionReuseCount,
                genericMergeElementVisitCount: rootCatalogShardGenericMergeElementVisitCount,
                shadowComparisonCount: rootCatalogShardShadowComparisonCount,
                shadowMismatchCount: rootCatalogShardShadowMismatchCount,
                lastShadowByteCount: rootCatalogShardLastShadowByteCount,
                roots: roots
            )
        }

        static func rootKindDiagnosticLabel(_ kind: WorkspaceRootKind) -> String {
            switch kind {
            case .primaryWorkspace: "primary_workspace"
            case .workspaceGitData: "workspace_git_data"
            case .supplementalSystem: "supplemental_system"
            case .sessionWorktree: "session_worktree"
            }
        }

        static func scopeDiagnosticLabel(_ scope: WorkspaceLookupRootScope) -> String {
            switch scope {
            case .visibleWorkspace:
                "visible_workspace"
            case .visibleWorkspacePlusGitData:
                "visible_workspace_plus_git_data"
            case .allLoaded:
                "all_loaded"
            case .allLoadedExcludingGitData:
                "all_loaded_excluding_git_data"
            case let .sessionBoundWorkspace(logicalRootPaths, physicalRootPaths):
                "session_bound_workspace(logical=\(logicalRootPaths.sorted().joined(separator: ","));physical=\(physicalRootPaths.sorted().joined(separator: ",")))"
            case let .validatedSessionBoundWorkspace(canonicalRoots, physicalRoots, _):
                "validated_session_bound_workspace(logical=\(canonicalRoots.map(\.standardizedFullPath).sorted().joined(separator: ","));physical=\(physicalRoots.map(\.standardizedFullPath).sorted().joined(separator: ",")))"
            }
        }

        static func debugElapsedMicroseconds(since start: UInt64, through end: UInt64) -> UInt64 {
            end >= start ? (end - start) / 1000 : 0
        }

        func scopedIngressBarrierDebugSnapshot(rootID: UUID) -> ScopedIngressBarrierDebugSnapshot {
            let now = debugNowNanoseconds()
            let state = scopedIngressBarrierFlightStatesByRootID[rootID]
            let active = state?.active.map { flight in
                ScopedIngressBarrierDebugSnapshot.Active(
                    targetWatcherWatermark: flight.target.watcherAcceptedWatermark.rawValue,
                    targetServicePublicationSequence: flight.target.acceptedServicePublicationSequence,
                    ageMilliseconds: Self.elapsedMilliseconds(
                        since: flight.startedAtNanoseconds,
                        now: now
                    )
                )
            }
            let pending = state?.pending.map { pending in
                ScopedIngressBarrierDebugSnapshot.Pending(
                    targetWatcherWatermark: pending.target.watcherAcceptedWatermark.rawValue,
                    targetServicePublicationSequence: pending.target.acceptedServicePublicationSequence,
                    ageMilliseconds: Self.elapsedMilliseconds(
                        since: pending.enqueuedAtNanoseconds,
                        now: now
                    )
                )
            }
            return ScopedIngressBarrierDebugSnapshot(
                launchCount: scopedIngressBarrierLaunchCountsByRootID[rootID] ?? 0,
                joinCount: scopedIngressBarrierJoinCountsByRootID[rootID] ?? 0,
                successorCount: scopedIngressBarrierSuccessorCountsByRootID[rootID] ?? 0,
                coalescedSuccessorCount: scopedIngressBarrierCoalescedSuccessorCountsByRootID[rootID] ?? 0,
                completionCount: scopedIngressBarrierCompletionCountsByRootID[rootID] ?? 0,
                noopCount: scopedIngressBarrierNoopCountsByRootID[rootID] ?? 0,
                totalWaitMilliseconds: scopedIngressBarrierTotalWaitMillisecondsByRootID[rootID] ?? 0,
                maxWaitMilliseconds: scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] ?? 0,
                active: active,
                pending: pending,
                lastCompleted: lastCompletedScopedIngressBarrierByRootID[rootID]
            )
        }

        func retainedReadSearchDiagnosticRootIDsForTesting() -> Set<UUID> {
            Set(scopedIngressBarrierLaunchCountsByRootID.keys)
                .union(scopedIngressBarrierJoinCountsByRootID.keys)
                .union(scopedIngressBarrierSuccessorCountsByRootID.keys)
                .union(scopedIngressBarrierCoalescedSuccessorCountsByRootID.keys)
                .union(scopedIngressBarrierCompletionCountsByRootID.keys)
                .union(scopedIngressBarrierNoopCountsByRootID.keys)
                .union(scopedIngressBarrierTotalWaitMillisecondsByRootID.keys)
                .union(scopedIngressBarrierMaxWaitMillisecondsByRootID.keys)
                .union(lastCompletedScopedIngressBarrierByRootID.keys)
                .union(publicationInvalidationHistoryByRootID.keys)
                .union(rootCrawlCountsByRootID.keys)
        }

        func recordScopedIngressBarrierCompletion(
            rootID: UUID,
            token: UInt64,
            target: ScopedIngressBarrierTarget,
            sample: WorkspaceIngressBarrierSample,
            startedAtNanoseconds: UInt64,
            completedAtNanoseconds: UInt64
        ) {
            guard rootStatesByID[rootID] != nil else { return }
            scopedIngressBarrierCompletionCountsByRootID[rootID, default: 0] += 1
            let durationMilliseconds = Self.elapsedMilliseconds(
                since: startedAtNanoseconds,
                now: completedAtNanoseconds
            )
            scopedIngressBarrierTotalWaitMillisecondsByRootID[rootID, default: 0] += durationMilliseconds
            scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] = max(
                scopedIngressBarrierMaxWaitMillisecondsByRootID[rootID] ?? 0,
                durationMilliseconds
            )
            guard token > (lastCompletedScopedIngressBarrierByRootID[rootID]?.token ?? 0) else { return }
            lastCompletedScopedIngressBarrierByRootID[rootID] = ScopedIngressBarrierDebugSnapshot.Completed(
                token: token,
                targetWatcherWatermark: target.watcherAcceptedWatermark.rawValue,
                targetServicePublicationSequence: target.acceptedServicePublicationSequence,
                publishedServicePublicationSequence: sample.publishedServicePublicationSequence,
                appliedServicePublicationSequence: sample.appliedServicePublicationSequence,
                appliedWatcherWatermark: sample.appliedWatcherWatermark,
                durationMilliseconds: durationMilliseconds
            )
        }

        func recordPublicationInvalidationDiagnostics(
            rootID: UUID,
            servicePublicationSequence: UInt64,
            watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark?,
            recorder: PublicationInvalidationRecorder
        ) {
            guard rootStatesByID[rootID] != nil else { return }
            let sample = makePublicationInvalidationDebugSample(
                servicePublicationSequence: servicePublicationSequence,
                watcherAcceptedWatermark: watcherAcceptedWatermark,
                recorder: recorder
            )
            var history = publicationInvalidationHistoryByRootID[rootID] ?? PublicationInvalidationHistoryState()
            history.totalObservedPublicationCount += 1
            history.samples.append(sample)
            if history.samples.count > Self.publicationInvalidationSampleLimit {
                history.samples.removeFirst(history.samples.count - Self.publicationInvalidationSampleLimit)
            }
            publicationInvalidationHistoryByRootID[rootID] = history
        }

        func makePublicationInvalidationDebugSample(
            servicePublicationSequence: UInt64,
            watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark?,
            recorder: PublicationInvalidationRecorder
        ) -> PublicationInvalidationDebugSample {
            PublicationInvalidationDebugSample(
                servicePublicationSequence: servicePublicationSequence,
                watcherAcceptedWatermark: watcherAcceptedWatermark?.rawValue,
                preparedDeltaCount: recorder.preparedDeltaCount,
                topologyInvalidationCount: recorder.topologyInvalidationCount,
                catalogGenerationAdvanceCount: recorder.catalogGenerationAdvanceCount,
                searchCatalogCacheClearCount: recorder.searchCatalogCacheClearCount,
                pathWorkerInvalidationRequestCount: recorder.pathWorkerInvalidationRequestCount,
                contentInvalidationCount: recorder.contentInvalidationCount,
                distinctContentKeyCount: recorder.distinctContentKeys.count,
                decodedCacheInvalidationRequestCount: recorder.decodedCacheInvalidationRequestCount,
                appliedIndexEventYieldCount: recorder.appliedIndexEventYieldCount
            )
        }

        static func elapsedMilliseconds(since start: UInt64, now: UInt64) -> UInt64 {
            guard now >= start else { return 0 }
            return (now - start) / 1_000_000
        }

        func searchDecodedContentCacheSnapshotForTesting() async -> WorkspaceSearchDecodedContentCache.Snapshot {
            await searchDecodedContentCache.snapshotForTesting()
        }

        func interactiveReadCacheSnapshotForTesting() async -> WorkspaceInteractiveReadCache.Snapshot {
            await interactiveReadCache.snapshotForTesting()
        }

        package func searchLaneSnapshotForTesting() async -> StoreBackedWorkspaceSearchLane.Snapshot {
            await storeBackedSearchLane.snapshotForTesting()
        }

        package func configureSearchLaneForTesting(
            _ configuration: StoreBackedWorkspaceSearchLane.Configuration
        ) async -> StoreBackedWorkspaceSearchLane.DebugConfigurationUpdateResult {
            await storeBackedSearchLane.configureForTesting(configuration)
        }

        func resetSearchLaneConfigurationForTesting() async -> StoreBackedWorkspaceSearchLane.DebugConfigurationUpdateResult {
            await storeBackedSearchLane.resetConfigurationForTesting()
        }

        func setSearchLanePermitAcquiredHandlerForTesting(
            _ handler: (@Sendable () async -> Void)?
        ) async {
            await storeBackedSearchLane.setPermitAcquiredHandlerForTesting(handler)
        }

        func setStoreEditDeferredPublicationDidRegisterHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async -> Void)?
        ) {
            storeEditDeferredPublicationDidRegisterHandler = handler
        }

        func setCreateFilePostDiskWriteHandlerForTesting(
            _ handler: (@Sendable (UUID, String) async throws -> Void)?
        ) {
            createFilePostDiskWriteHandlerForTesting = handler
        }

        func setSearchContentReadChunkHandlerForTesting(
            rootID: UUID,
            _ handler: (@Sendable (String) async -> Void)?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setContentReadChunkHandlerForTesting(handler)
        }

        func resetSearchContentFingerprintRequestCountForTesting(rootID: UUID) async throws {
            let state = try state(for: rootID)
            await state.service.resetContentFingerprintRequestCountForTesting()
        }

        func searchContentFingerprintRequestCountForTesting(rootID: UUID) async throws -> Int {
            let state = try state(for: rootID)
            return await state.service.contentFingerprintRequestCountSnapshotForTesting()
        }

        func setCachedSearchContentWatcherActiveOverrideForTesting(
            rootID: UUID,
            _ isActive: Bool?
        ) async throws {
            let state = try state(for: rootID)
            await state.service.setCachedSearchContentWatcherActiveOverrideForTesting(isActive)
        }
    #endif
}
