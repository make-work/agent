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

package actor WorkspaceFileContextStore {
    let restorePerfRecorder: any WorkspaceRestorePerfRecording
    /// Immutable, Sendable per-store dependency; synchronous callers do not access actor state.
    package nonisolated let perfRecorder: any AgentModePerfRecording

    #if DEBUG
        var rootLoadWillStartHandler: (@Sendable (String) async -> Void)?
        var rootLoadWillReturnHandlerForTesting: (@Sendable (String, UUID) async -> Void)?
        var rootLoadWaiterDidEnterHandlerForTesting: (@Sendable (String, Bool) -> Void)?
        var observeRepositoryExcludesWillBeginHandlerForTesting: (@Sendable (UUID, String) async -> Void)?
        var rootLoadCleanupTaskDidLaunchHandlerForTesting: (@Sendable (Task<Void, Never>) -> Void)?
        enum RootLoadSettlementPhase: Equatable {
            case flightCleanup
            case sharedDelivery
        }

        var rootLoadSettlementHandlerForTesting: (@Sendable (String, RootLoadSettlementPhase) async -> Void)?
        var sessionWorktreeDrainDidEnterLoadFlightWaitHandler: (@Sendable () -> Void)?
        var sessionWorktreeDrainLoadFlightWaiterCount = 0
        var rootLoadDidJoinInFlightHandler: (@Sendable (String) async -> Void)?
        var rootUnloadDidDetachHandler: (@Sendable ([String]) async -> Void)?
        var contextBuilderSelectionCandidateEligibilityDidResolveHandler: (@Sendable (UUID) async -> Void)?
        var contextBuilderSelectionCandidateDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var publishedGitArtifactIngressDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var interactiveReadFingerprintDidResolveHandler: (@Sendable () async -> Void)?
        var explicitMaterializationDidAcquireRootMutationTokenHandler: (@Sendable (FileSystemService) async -> Void)?
        var postWriteCatalogRegistrationDidBeginHandler: (@Sendable (UUID, String) async -> Void)?
        var watcherSinkWillApplyHandler: (@Sendable (UUID) async -> Void)?
        var storeEditDeferredPublicationDidRegisterHandler: (@Sendable (UUID, String) async -> Void)?
        var createFilePostDiskWriteHandlerForTesting: (@Sendable (UUID, String) async throws -> Void)?
        var publisherIngressWillWaitHandler: (@Sendable (Set<UUID>) async -> Void)?
        var watcherPublisherIngressDidOpenHandler: (@Sendable (UUID, UUID) async -> Void)?
        var watcherInfrastructureDidJoinFlightHandler: (@Sendable (UUID, UUID) async -> Void)?
        var watcherServiceStateWillReconcileHandler: (@Sendable (UUID, Bool) async -> Void)?
        var watcherStopWillBeginHandler: (@Sendable (UUID) async -> Void)?
        var wrappedWatcherRecoveryDidSnapshotManagedOnlyIgnoredFilePathsHandler: (@Sendable (UUID) async -> Void)?
        var wrappedWatcherRecoveryWillRestoreLatestManagedOnlyIgnoredFilePathsHandler: (@Sendable (UUID) async -> Void)?
        var postWriteCatalogRegistrationDidReturnHandler: (@Sendable (UUID, String) async -> Void)?
        var rootUnloadTerminationDidCompleteHandler: (@Sendable (WorkspaceRootUnloadTerminationDiagnostics) async -> Void)?
        var appliedIngressDidCaptureWatermarksHandler: (@Sendable ([UUID: UInt64]) async -> Void)?
        var scopedIngressBarrierWillFlushHandler: (@Sendable (UUID) async -> Void)?
        enum ExactFileGateTargetForTesting {
            case candidateProbe(
                purpose: ExactFileCandidatePurpose,
                rootID: UUID,
                serialPosition: Int
            )
            case suspension(point: ExactFileSuspensionPoint, rootID: UUID)
        }

        struct ExactFileGateForTesting {
            let target: ExactFileGateTargetForTesting
            let wait: @Sendable () async -> Void
        }

        var exactFileGateForTesting: ExactFileGateForTesting?
        var watcherActivationFailurePointForNewServicesForTesting: FileSystemService.WatcherActivationFailurePoint?
        var seededShardPreparationShouldFailForTesting = false
        var pendingSeededRootDidBecomeReadyHandler: (@Sendable (String) async -> Void)?
        var pendingSeededRootDidActivateHandler: (@Sendable (String) async -> Void)?
        var seededPublicationActivationShouldFailForTesting = false
        var publishedSeededAuthorityFullCrawlCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierLaunchCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierJoinCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierSuccessorCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierCoalescedSuccessorCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierCompletionCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierNoopCountsByRootID: [UUID: Int] = [:]
        var scopedIngressBarrierTotalWaitMillisecondsByRootID: [UUID: UInt64] = [:]
        var scopedIngressBarrierMaxWaitMillisecondsByRootID: [UUID: UInt64] = [:]
        var lastCompletedScopedIngressBarrierByRootID: [UUID: ScopedIngressBarrierDebugSnapshot.Completed] = [:]
        var publicationInvalidationHistoryByRootID: [UUID: PublicationInvalidationHistoryState] = [:]
        var rootCrawlCountsByRootID: [UUID: Int] = [:]
        var nextCatalogInvalidationSequence: UInt64 = 0
        var catalogInvalidationHistory: [CatalogInvalidationDebugEvent] = []
        var catalogRebuildCount = 0
        var catalogRebuildFilterMicroseconds: UInt64 = 0
        var catalogRebuildSortMicroseconds: UInt64 = 0
        var catalogRebuildFileSortMicroseconds: UInt64 = 0
        var catalogRebuildFolderSortMicroseconds: UInt64 = 0
        var catalogRebuildSortResidualMicroseconds: UInt64 = 0
        var catalogRebuildSortReconciliationDeltaMicroseconds: Int64 = 0
        var catalogRebuildSortInvocationCount = 0
        var catalogRebuildSortFileInputCount = 0
        var catalogRebuildSortFolderInputCount = 0
        var catalogRebuildMaterializationMicroseconds: UInt64 = 0
        var catalogRebuildPathIndexKeyMicroseconds: UInt64 = 0
        var catalogRebuildPathIndexConstructionMicroseconds: UInt64 = 0
        var catalogRebuildCompositionCacheResidualMicroseconds: UInt64 = 0
        var catalogRebuildTotalMicroseconds: UInt64 = 0
        var catalogRebuildLastFileCount = 0
        var catalogRebuildLastRootCount = 0
        var rootCatalogShardBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFullPathIndexBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardOverlayPathIndexBuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardPatchCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardAuthoritativeRebuildCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFallbackCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardFallbackReasonCountsByRootID: [UUID: [RootCatalogShardFallbackReason: Int]] = [:]
        var rootCatalogShardFallbackLifetimeIDsByRootID: [UUID: UUID] = [:]
        var rootCatalogShardBackstopCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardMaxLiveGenerationCountsByRootID: [UUID: Int] = [:]
        var rootCatalogShardSingleShardCompositionReuseCount = 0
        var rootCatalogShardGenericMergeElementVisitCount = 0
        var rootCatalogShardShadowComparisonCount = 0
        var rootCatalogShardShadowMismatchCount = 0
        var rootCatalogShardLastShadowByteCount = 0
        var primaryRootQueryabilityFailuresForTesting: [UUID: PrimaryRootQueryabilityFailureForTesting] = [:]
        var rootLifetimeTokenWillRevokeHandlerForTesting: (@Sendable (UUID, Bool) -> Void)?
    #endif

    var rootLifetimeTokensByID: [UUID: WorkspaceContextRootLifetimeToken] = [:]
    var rootStatesByID: [UUID: RootState] = [:]

    package struct RootRetention {
        let id: UUID
        let lifetimeTokens: [WorkspaceContextRootLifetimeToken]

        /// Synchronous revocation of the exact roots retained by this receipt. This does not
        /// prove receipt ownership or workspace admission; the lease must still be unreleased.
        package var rootLifetimesAreCurrent: Bool {
            lifetimeTokens.allSatisfy(\.isCurrent)
        }
    }

    struct RetainedRootLifetime: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    var rootRetentions: [UUID: Set<RetainedRootLifetime>] = [:]
    var rootRetentionCounts: [RetainedRootLifetime: Int] = [:]
    var deferredRootUnloads: Set<RetainedRootLifetime> = []

    package struct RootPresentationHandoff {
        package let store: WorkspaceFileContextStore
        package let root: WorkspaceRootRecord
        let id: UUID
        let lifetimeID: UUID
        let attachmentGeneration: UInt64
    }

    struct RootPresentationState {
        var deliveryGeneration: UInt64 = 0
        var attachmentGeneration: UInt64 = 0
        var pendingHandoffs = Set<UUID>()
        var attachedViewports = Set<DomainWorkspaceViewportID>()
        var runtimePresentationRetentions = Set<UUID>()

        var isPresented: Bool {
            !attachedViewports.isEmpty || !runtimePresentationRetentions.isEmpty
        }

        var deliveryWaiters: RootLoadFlightWaiterTracker?

        var blocksRemoval: Bool {
            isPresented || !pendingHandoffs.isEmpty || deliveryWaiters?.hasActiveWaiters() == true
        }
    }

    var rootPresentations: [RetainedRootLifetime: RootPresentationState] = [:]
    var rootIDsByStandardizedPath: [String: UUID] = [:]
    var foldersByID: [UUID: WorkspaceFolderRecord] = [:]
    var filesByID: [UUID: WorkspaceFileRecord] = [:]
    var folderIDsByStandardizedFullPath: [String: UUID] = [:]
    var fileIDsByStandardizedFullPath: [String: UUID] = [:]
    var managedOnlyFileIDs = Set<UUID>()
    var managedOnlyFolderIDs = Set<UUID>()
    var rootLoadOrder: [UUID] = []
    /// Position of each folder in the workspace, by exact standardized path.
    var shownRootOrder: [String: Int] = [:]
    /// Changed only by `publishShownRoots()`. The subject does its own locking.
    nonisolated(unsafe) let shownRootsSubject = ShownRootsSubject([])
    var unloadingRootPaths: Set<String> = []
    var unloadWaitersByRootPath: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]
    var rootLoadFlightsByPath: [String: RootLoadFlight] = [:]
    var rootLoadConfigurationsByPath: [String: RootLoadConfiguration] = [:]
    var unfinalizedLoadedRootIDs = Set<UUID>()
    var catalogGenerationsByScope: [WorkspaceLookupRootScope: UInt64] = [
        .visibleWorkspace: 0,
        .visibleWorkspacePlusGitData: 0,
        .allLoaded: 0
    ]
    var catalogGenerationsByRootID: [UUID: UInt64] = [:]
    var fileExtensionSummariesByRootID: [UUID: FileExtensionCatalogSummary] = [:]
    var sessionCatalogGenerationStatesByScope: [WorkspaceLookupRootScope: SessionCatalogGenerationState] = [:]
    var nextSessionCatalogGeneration: UInt64 = 0
    var nextSessionCatalogGenerationAccessSequence: UInt64 = 0
    var searchCatalogSnapshotsByScope: [WorkspaceLookupRootScope: SearchCatalogSnapshotCacheEntry] = [:]
    var nextSearchCatalogSnapshotAccessSequence: UInt64 = 0
    var publishedRootCatalogShardsByRootID: [UUID: RootCatalogShard] = [:]
    struct RootSeedSearchShadow {
        let scope: WorkspaceRootSeedShadowScope
        let control: WorkspaceProjectedPathSearchShadowControl
    }

    var rootSeedSearchShadowsByRootID: [UUID: RootSeedSearchShadow] = [:]
    var rootCatalogShardWeakReferencesByRootID: [UUID: [WeakRootCatalogShardReference]] = [:]
    var rootCatalogShardDeltaStatesByRootID: [UUID: RootCatalogShardDeltaState] = [:]
    var pathMatchSnapshotIdentitiesByScope: [WorkspaceLookupRootScope: PathMatchCacheIdentity] = [:]
    var staticPathMatchSnapshotsByScope: [WorkspaceLookupRootScope: StaticPathMatchSnapshotCacheEntry] = [:]
    var nextStaticPathMatchSnapshotAccessSequence: UInt64 = 0
    let storeBackedSearchLane: StoreBackedWorkspaceSearchLane
    let rootReusableSnapshotCoordinator: WorkspaceRootReusableSnapshotCoordinator
    let rootMaterializationHintEvaluator: WorkspaceRootMaterializationHintEvaluator
    let rootSeedPlanner: WorkspaceRootSeedPlanner
    let workspaceStateAuthority: GitWorkspaceStateAuthority
    let worktreeSeedGitService: any WorkspaceGitClient
    let fileSystemFactory: WorkspaceFileSystemServiceFactory
    let searchDecodedContentCache = WorkspaceSearchDecodedContentCache()
    let interactiveReadCache = WorkspaceInteractiveReadCache()
    let searchContentSchedulerOwnerID = UUID()
    let interactiveReadSchedulerOwnerID = UUID()
    #if os(macOS)
        let searchContentMemoryPressureSource: DispatchSourceMemoryPressure
    #endif
    var searchContentInvalidationEpochsByFileID: [UUID: UInt64] = [:]
    var nextSearchContentInvalidationEpoch: UInt64 = 0
    var activePublicationInvalidationBatch: PublicationInvalidationBatch?
    static let maxCachedSearchCatalogSnapshotScopes = 16
    static let maxCachedStaticPathMatchSnapshotScopes = 16
    static let maxCachedSessionCatalogGenerationStates = 32
    /// Bounds tracked shard objects across overlapping readers/index builds, not independent
    /// array/index storage. Reclaim old cache-owned leases first; at the remaining reader cap,
    /// callers receive an authoritative uncached rebuild until those ARC leases drain.
    static let maxLiveRootCatalogShardGenerationsPerRoot = 8
    // The checked-in WI-3 baseline (`docs/investigations/mcp-tool-throughput-wi3-baseline-2026-06-11.md`)
    // records authoritative catalog rebuild work in roots/files, and its fixture
    // proves a three-file/two-root rebuild, but it does not establish a multi-record crossover.
    // Patch exactly one logical catalog record—the common single-file watcher case—and rebuild for
    // every broader batch until measured evidence supports increasing this deliberately conservative cap.
    static let maxRootCatalogShardPatchLogicalMutationCount = 1
    let pathMatchWorker = PathMatchWorker()
    #if DEBUG
        var filesInRootRequestCountForTesting = 0
        var fileTreeFolderSnapshotVisitCountForTesting = 0
        var indexDeltaPathsExistForTesting = false
        struct IndexDeltaPublicationWork {
            var ancestorMembershipProbes = 0
            var indexedFileVisits = 0
            var parentFolderProbes = 0
            var eventSortComparisons = 0
            var sharedRootInventoryRecords = 0
        }

        var indexDeltaPublicationWorkForTesting: IndexDeltaPublicationWork?
        var appliedIndexRecordLookupRequestCountForTesting = 0
        var appliedIndexRecordLookupRequestedRecordCountForTesting = 0
        var appliedIndexRootSnapshotRequestCountForTesting = 0
    #endif
    var pathMutationTokensByID: [UUID: PathMutationToken] = [:]
    var rootMutationTokensByRootEpoch: [WorkspaceCodemapRootEpoch: RootMutationToken] = [:]
    var rootMutationWaitersByRootEpoch: [
        WorkspaceCodemapRootEpoch: [UUID: CheckedContinuation<Void, Never>]
    ] = [:]
    var pathMutationWaitersByRootEpoch: [
        WorkspaceCodemapRootEpoch: [UUID: CheckedContinuation<Void, Never>]
    ] = [:]
    var fileSystemDeltaContinuations: [UUID: (
        accepts: @Sendable (FileSystemDelta) -> Bool,
        continuation: AsyncStream<WorkspaceFileSystemDeltaEvent>.Continuation
    )] = [:]
    var appliedIndexContinuations: [UUID: AsyncStream<WorkspaceAppliedIndexBatchEvent>.Continuation] = [:]
    var searchCatalogChangeContinuations: [
        UUID: (
            rootScope: WorkspaceLookupRootScope,
            continuation: AsyncStream<WorkspaceSearchCatalogChangeEvent>.Continuation
        )
    ] = [:]
    var appliedIndexGenerationsByRootID: [UUID: UInt64] = [:]
    var sliceRebaseSourceCache = WorkspaceSliceRebaseSourceCache()
    var watcherPublisherAttachmentsByKey: [WatcherInfrastructureKey: WatcherPublisherAttachment] = [:]
    var watcherInfrastructureFlightsByKey: [WatcherInfrastructureKey: WatcherInfrastructureFlight] = [:]
    var explicitWatcherDemandRootIDs = Set<UUID>()
    var explicitWatcherDemandGenerationByKey: [WatcherInfrastructureKey: UInt64] = [:]
    var latestSessionWorktreeOwnershipGenerationByOwnerID: [UUID: UInt64] = [:]
    var installedSessionWorktreeOwnershipTokenByOwnerID: [UUID: WorkspaceSessionWorktreeOwnershipToken] = [:]
    var sessionWorktreeOwnershipRecordsByToken: [WorkspaceSessionWorktreeOwnershipToken: SessionWorktreeOwnershipRecord] = [:]
    var sessionWorktreeOwnershipTokensByRootLifetime: [SessionWorktreeRootLifetimeKey: Set<WorkspaceSessionWorktreeOwnershipToken>] = [:]
    var sessionWorktreeReservationTokensByStandardizedPath: [String: Set<WorkspaceSessionWorktreeOwnershipToken>] = [:]
    var sessionWorktreeReservedPathsByToken: [WorkspaceSessionWorktreeOwnershipToken: Set<String>] = [:]
    var sessionWorktreeReservationLoadFlightsByToken: [WorkspaceSessionWorktreeOwnershipToken: [String: RootLoadFlight]] = [:]
    #if DEBUG
        var sessionWorktreeOrphanLoadCleanupsByID: [UUID: SessionWorktreeOrphanLoadCleanup] = [:]
        var sessionWorktreeOrphanLoadCleanupOverflowCount = 0
        static let maximumSessionWorktreeOrphanLoadCleanupRecords = 64
    #endif
    var pendingSeededRootsByID: [WorkspacePendingSeededRootID: PendingSeededRoot] = [:]
    var pendingSeededRootIDsByStandardizedPath: [String: WorkspacePendingSeededRootID] = [:]
    #if DEBUG
        var pendingReceiptConsumptionDecisionByToken: [
            WorkspaceSessionWorktreeOwnershipToken:
                (correlationID: UUID, decision: WorkspaceContextStartupInstrumentation.ReceiptConsumptionDecision)
        ] = [:]
    #endif
    var pendingSeededRootVisibilityWaitersByPath: [
        String: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    struct RepositoryExcludeObservation {
        let lifetimeID: UUID
        let repositoryKey: GitWorkspaceAuthorityRepositoryKey
        let token: GitWorkspaceMetadataMonitor.RetainToken
        var appliedDigest: String?
        var invalidationGeneration: UInt64 = 0
        var isBlocked = false
    }

    enum RepositoryExcludeReconciliationError: Error {
        case unstableIgnorePolicy
    }

    #if DEBUG
        var repositoryExcludeWillPublishHandlerForTesting: (@Sendable () async -> Void)?
    #endif
    var repositoryExcludeObservations: [UUID: RepositoryExcludeObservation] = [:]
    var repositoryExcludeRootsByRepository: [GitWorkspaceAuthorityRepositoryKey: Set<UUID>] = [:]
    var repositoryExcludeReconciliationTasks: [UUID: Task<Void, Never>] = [:]
    var repositoryExcludeDirtyRoots: Set<UUID> = []
    var seededAuthorityInvalidationListenerTask: Task<Void, Never>?
    var publishedSeededAuthorityFencesByRootID: [UUID: GitWorkspacePendingInitializationAuthorityFence] = [:]
    var publishedSeededAuthorityClaimsByRootID: [UUID: WorkspaceRootSeedServingAuthorityClaim] = [:]
    var publishedSeededAuthorityStatesByRootID: [UUID: PublishedSeededAuthorityState] = [:]
    var publishedSeededAuthorityWaitersByRootID: [
        UUID: [UUID: CheckedContinuation<Void, Error>]
    ] = [:]
    var seededAuthorityPendingGenerationByRootID: [UUID: UInt64] = [:]
    var seededAuthorityReconciliationTasksByRootID: [UUID: Task<Void, Never>] = [:]
    let publisherIngressCoordinator: WorkspaceFileSystemIngressCoordinator
    let unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy
    let startupFeatureFlags: WorktreeStartupFeatureFlags
    #if DEBUG
        var automaticReusableSnapshotAdmissionResultsByRootIDForTesting: [
            UUID: WorkspaceRootReusableSnapshotCoordinator.ObservationResult
        ] = [:]
    #endif
    var scopedIngressBarrierFlightStatesByRootID: [UUID: ScopedIngressBarrierRootFlightState] = [:]
    var completedScopedIngressBarrierCutsByRootID: [UUID: ScopedIngressBarrierCompletedCut] = [:]
    var nextScopedIngressBarrierToken: UInt64 = 0
    /// Coordination fan-out only: barriers await producers and must never hold a host-work lease.
    static let maxConcurrentScopedIngressBarriers = ContentReadConcurrencyCapacity.maximumConcurrentReads
    #if DEBUG
        let debugNowNanoseconds: @Sendable () -> UInt64
        let isCatalogShardShadowValidationEnabled: Bool
        let pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy
    #endif

    #if DEBUG
        package init(
            host: WorkspaceFileContextHost,
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            debugNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            enableCatalogShardShadowValidation: Bool = true,
            pathSearchCompactionPolicyForTesting: WorkspacePathSearchCompactionPolicy = .production,
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            rootReusableSnapshotCoordinator = host.rootReusableSnapshotCoordinator
            rootMaterializationHintEvaluator = host.rootMaterializationHintEvaluator
            rootSeedPlanner = host.rootSeedPlanner
            workspaceStateAuthority = host.workspaceStateAuthority
            worktreeSeedGitService = host.worktreeSeedGitService
            fileSystemFactory = host.fileSystemFactory
            storeBackedSearchLane = StoreBackedWorkspaceSearchLane(configuration: searchLaneConfiguration)
            self.debugNowNanoseconds = debugNowNanoseconds
            self.unloadTerminationPolicy = unloadTerminationPolicy
            self.startupFeatureFlags = startupFeatureFlags
            self.restorePerfRecorder = restorePerfRecorder
            self.perfRecorder = perfRecorder
            isCatalogShardShadowValidationEnabled = enableCatalogShardShadowValidation
            self.pathSearchCompactionPolicyForTesting = pathSearchCompactionPolicyForTesting
            publisherIngressCoordinator = WorkspaceFileSystemIngressCoordinator(debugNowNanoseconds: debugNowNanoseconds)
            #if os(macOS)
                let source = DispatchSource.makeMemoryPressureSource(
                    eventMask: [.warning, .critical],
                    queue: .global(qos: .utility)
                )
                searchContentMemoryPressureSource = source
                source.setEventHandler { [weak self] in
                    Task { await self?.clearSearchDecodedContentCache() }
                }
                source.activate()
            #endif
        }
    #else
        package init(
            host: WorkspaceFileContextHost,
            searchLaneConfiguration: StoreBackedWorkspaceSearchLane.Configuration = .production,
            unloadTerminationPolicy: WorkspaceRootUnloadTerminationPolicy = .production,
            startupFeatureFlags: WorktreeStartupFeatureFlags = .standaloneOperationalDefault(),
            restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
            perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
        ) {
            rootReusableSnapshotCoordinator = host.rootReusableSnapshotCoordinator
            rootMaterializationHintEvaluator = host.rootMaterializationHintEvaluator
            rootSeedPlanner = host.rootSeedPlanner
            workspaceStateAuthority = host.workspaceStateAuthority
            worktreeSeedGitService = host.worktreeSeedGitService
            fileSystemFactory = host.fileSystemFactory
            storeBackedSearchLane = StoreBackedWorkspaceSearchLane(configuration: searchLaneConfiguration)
            self.unloadTerminationPolicy = unloadTerminationPolicy
            self.startupFeatureFlags = startupFeatureFlags
            self.restorePerfRecorder = restorePerfRecorder
            self.perfRecorder = perfRecorder
            publisherIngressCoordinator = WorkspaceFileSystemIngressCoordinator()
            #if os(macOS)
                let source = DispatchSource.makeMemoryPressureSource(
                    eventMask: [.warning, .critical],
                    queue: .global(qos: .utility)
                )
                searchContentMemoryPressureSource = source
                source.setEventHandler { [weak self] in
                    Task { await self?.clearSearchDecodedContentCache() }
                }
                source.activate()
            #endif
        }
    #endif

    deinit {
        seededAuthorityInvalidationListenerTask?.cancel()
        for task in repositoryExcludeReconciliationTasks.values {
            task.cancel()
        }
        let excludeTokens = repositoryExcludeObservations.values.map(\.token)
        let authority = workspaceStateAuthority
        Task { for token in excludeTokens {
            await authority.releaseMetadataObservation(token)
        } }
        for token in rootLifetimeTokensByID.values {
            token.revoke()
        }
        #if os(macOS)
            searchContentMemoryPressureSource.cancel()
        #endif
        for attachment in watcherPublisherAttachmentsByKey.values {
            attachment.cancel()
        }
        for flight in watcherInfrastructureFlightsByKey.values {
            flight.task.cancel()
        }
        for subscription in fileSystemDeltaContinuations.values {
            subscription.continuation.finish()
        }
        for continuation in appliedIndexContinuations.values {
            continuation.finish()
        }
        for subscription in searchCatalogChangeContinuations.values {
            subscription.continuation.finish()
        }
    }
}
