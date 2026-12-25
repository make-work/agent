import Combine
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
        package enum RootCatalogShardFallbackReason: String, CaseIterable, Hashable {
            case missingReusableShard
            case generationGap
            case fullResync
            case unsafeOrAmbiguousBatch
            case retentionBoundary
            case patchThresholdExceeded
            case patchApplicationBackstop
            case shadowValidationMismatch
        }

        package struct RootCatalogShardGenerationDebugSnapshot: Equatable {
            package let rootID: UUID
            package let lifetimeID: UUID?
            package let publishedTopologyGeneration: UInt64?
            package let liveTopologyGenerations: [UInt64]
            package let retainedTopologyGenerations: [UInt64]
            package let buildCount: Int
            package let pathIndexBuildCount: Int
            package let overlayPathIndexBuildCount: Int
            package let patchCount: Int
            package let authoritativeRebuildCount: Int
            package let fallbackCount: Int
            package let fallbackReasonCounts: [RootCatalogShardFallbackReason: Int]
            package let lastAppliedIndexGeneration: UInt64?
            package let deltaStateDirty: Bool
            package let backstopCount: Int
            package let maxLiveGenerationCount: Int
        }

        package struct RootCatalogShardDebugSnapshot: Equatable {
            package let liveGenerationCapPerRoot: Int
            package let maxPatchLogicalMutationCount: Int
            package let publishedShardCount: Int
            package let totalBuildCount: Int
            package let totalBackstopCount: Int
            let singleShardCompositionReuseCount: Int
            let genericMergeElementVisitCount: Int
            package let shadowComparisonCount: Int
            package let shadowMismatchCount: Int
            package let lastShadowByteCount: Int
            package let roots: [RootCatalogShardGenerationDebugSnapshot]
        }

        package struct StoreWorkDiagnosticsSnapshot: Equatable {
            package let invalidations: [CatalogInvalidationDebugEvent]
            package let catalogRebuild: CatalogRebuildDebugSnapshot
            package let rootCatalogShards: RootCatalogShardDebugSnapshot
        }

        struct PublishedSeededAuthorityDebugSnapshot: Equatable {
            let epoch: UInt64
            let isBlocked: Bool
            let activeMutationDepth: Int
            let isReconciling: Bool
            let reconciliationFailed: Bool
            let waiterCount: Int
            let fullCrawlCount: Int
        }

        package struct ReadSearchRootDiagnosticsSnapshot: Equatable {
            package let rootID: UUID
            package let rootToken: UUID
            package let rootPath: String
            package let rootKind: String
            package let crawlCount: Int
            package let watcherActive: Bool
            package let explicitWatcherDemand: Bool
            package let sessionWorktreeOwnerCount: Int
            package let ingress: WorkspaceFileSystemIngressCoordinator.DebugSnapshot
            package let barrier: ScopedIngressBarrierDebugSnapshot
            package let freshness: FileSystemService.FreshnessWorkDiagnosticsSnapshot
            package let invalidation: PublicationInvalidationHistoryDebugSnapshot
            package let producedAppliedIndexGeneration: UInt64
        }

        package struct ApplyEditsRebaseProbePathSnapshot: Equatable {
            package let rootID: UUID
            package let rootLifetimeID: UUID
            package let rootToken: UUID
            package let rootPath: String
            package let fileID: UUID
            package let fullPath: String
            package let relativePath: String
            package let isSessionWorktree: Bool
            package let producedAppliedIndexGeneration: UInt64
        }

        final class PublicationInvalidationRecorder: @unchecked Sendable {
            let preparedDeltaCount: Int
            var topologyInvalidationCount = 0
            var catalogGenerationAdvanceCount = 0
            var searchCatalogCacheClearCount = 0
            var pathWorkerInvalidationRequestCount = 0
            var contentInvalidationCount = 0
            var decodedCacheInvalidationRequestCount = 0
            var appliedIndexEventYieldCount = 0
            var distinctContentKeys = Set<WorkspaceSearchContentCacheKey>()

            init(preparedDeltaCount: Int) {
                self.preparedDeltaCount = preparedDeltaCount
            }
        }

        struct PublicationInvalidationHistoryState {
            var totalObservedPublicationCount = 0
            var samples: [PublicationInvalidationDebugSample] = []
        }

        @TaskLocal static var activePublicationInvalidationRecorder: PublicationInvalidationRecorder?
        static let publicationInvalidationSampleLimit = 32
    #endif

    #if DEBUG
        /// Follows value copies of a root without changing its canonical indexes.
        final class RootMutationOwnership: Sendable {}
    #endif

    struct RootState {
        let lifetimeID: UUID
        let root: WorkspaceRootRecord
        var service: FileSystemService
        var folderIDsByRelativePath: [String: UUID]
        var fileIDsByRelativePath: [String: UUID]
        var childFolderIDsByFolderID: [UUID: [UUID]]
        var childFileIDsByFolderID: [UUID: [UUID]]
        var fileExtensionCounts: [String: Int] = [:]
        #if DEBUG
            var mutationOwnership = RootMutationOwnership()
        #endif
    }

    struct FileExtensionCatalogSummary {
        let generation: UInt64
        let extensions: Set<String>
    }

    struct PendingSeededRoot {
        let id: WorkspacePendingSeededRootID
        let token: WorkspaceSessionWorktreeOwnershipToken
        let bindingFingerprint: String
        let standardizedPath: String
        let initializationID: FileSystemSeedInitializationID
        let loadConfiguration: RootLoadConfiguration
        let startupContext: WorktreeStartupContext
        var phase: WorkspacePendingSeededRootPhase
        var state: RootState
        var indexes: RootIndexBuffers
        var captureIdentity: FileSystemSeedCaptureIdentity?
        var authorityFence: GitWorkspacePendingInitializationAuthorityFence?
        var authorityInvalidationGeneration: UInt64
        var authorityAcceptedMetadataWatermark: UInt64
        var authorityMutationDepth: Int
        var snapshot: WorkspaceRootReusableSnapshot?
        var targetPlanHandle: WorkspaceRootTargetSeedPlanHandle?
        var authorityClaim: WorkspaceRootSeedServingAuthorityClaim?
        var attachment: WatcherPublisherAttachment?
        var preparedShard: RootCatalogShard?
        var lastAppliedServicePublicationSequence: UInt64
        var lastAppliedWatcherWatermark: FileSystemWatcherIngressMailbox.Watermark
        var activationProof: FileSystemSeedPublicationActivationProof?
        var terminalFallbackReason: WorkspaceRootSeedFallbackReason?
    }

    struct PublishedSeededAuthorityState {
        var epoch: UInt64
        var pendingInvalidationGeneration: UInt64?
        var pendingAcceptedMetadataWatermark: UInt64
        var activeMutationDepth: Int
        var isBlocked: Bool
        var isReconciling: Bool
        var reconciliationFailed: Bool
        var fullCrawlAttemptedGeneration: UInt64?
        var fullCrawlCompletedGeneration: UInt64?
    }

    enum PendingSeededRootAttempt {
        case prepared(WorkspacePendingSeededRootPreparation)
        case fallback(WorkspaceRootSeedFallbackReason)
    }

    struct DetachedWatcherStop {
        let index: Int
        let rootID: UUID
        let rootPath: String
        let completionLatch: WorkspaceRootUnloadCompletionLatch
        let task: Task<Void, Never>
    }

    struct RootLoadConfiguration: Hashable {
        let kind: WorkspaceRootKind
        let gitignorePolicyIdentity: WorkspaceGitignorePolicyIdentity
        let respectRepoIgnore: Bool
        let respectCursorignore: Bool
        let skipSymlinks: Bool
        let enableHierarchicalIgnores: Bool
    }

    struct RootLoadCompletionIdentity {
        let rootID: UUID
        let lifetimeID: UUID
        let presentationDelivery: UInt64
    }

    final class RootLoadFlightCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var completionIdentity: RootLoadCompletionIdentity?

        func record(rootID: UUID, lifetimeID: UUID, presentationDelivery: UInt64) {
            lock.lock()
            completionIdentity = RootLoadCompletionIdentity(
                rootID: rootID,
                lifetimeID: lifetimeID,
                presentationDelivery: presentationDelivery
            )
            lock.unlock()
        }

        func identity() -> RootLoadCompletionIdentity? {
            lock.lock()
            let identity = completionIdentity
            lock.unlock()
            return identity
        }
    }

    final class RootLoadFlightWaiterTracker: @unchecked Sendable {
        enum WaiterKind {
            case owning
            case shared
        }

        enum CancellationAction {
            case cancelUnderlyingTask
            case cancelWaiterOnly
        }

        private let lock = NSLock()
        private var owningWaiterIDs = Set<UUID>()
        private var sharedWaiterIDs = Set<UUID>()
        private var ownerIDByWaiterID: [UUID: UUID] = [:]
        private var cancellationOwnerCounts: [UUID: Int] = [:]
        private var hadOwningWaiter = false
        private var deferredCancelRequested = false
        private var deliveredRootToSharedCaller = false

        func enter(kind: WaiterKind, cancellationOwnerID: UUID? = nil) -> UUID {
            let waiterID = UUID()
            lock.lock()
            switch kind {
            case .owning:
                hadOwningWaiter = true
                owningWaiterIDs.insert(waiterID)
            case .shared:
                sharedWaiterIDs.insert(waiterID)
            }
            if let cancellationOwnerID {
                ownerIDByWaiterID[waiterID] = cancellationOwnerID
                cancellationOwnerCounts[cancellationOwnerID, default: 0] += 1
            }
            lock.unlock()
            return waiterID
        }

        private func removeOwnerLocked(for waiterID: UUID) {
            guard let ownerID = ownerIDByWaiterID.removeValue(forKey: waiterID) else { return }
            let remaining = (cancellationOwnerCounts[ownerID] ?? 1) - 1
            if remaining > 0 {
                cancellationOwnerCounts[ownerID] = remaining
            } else {
                cancellationOwnerCounts.removeValue(forKey: ownerID)
            }
        }

        func cancelWaiter(_ waiterID: UUID, kind: WaiterKind) -> CancellationAction {
            lock.lock()
            defer { lock.unlock() }
            switch kind {
            case .owning:
                guard owningWaiterIDs.remove(waiterID) != nil else {
                    return .cancelWaiterOnly
                }
                if sharedWaiterIDs.isEmpty, owningWaiterIDs.isEmpty {
                    return .cancelUnderlyingTask
                }
                deferredCancelRequested = true
                return .cancelWaiterOnly
            case .shared:
                guard sharedWaiterIDs.remove(waiterID) != nil else {
                    return .cancelWaiterOnly
                }
                if sharedWaiterIDs.isEmpty, owningWaiterIDs.isEmpty, deferredCancelRequested {
                    return .cancelUnderlyingTask
                }
                return .cancelWaiterOnly
            }
        }

        func exit(_ waiterID: UUID, kind: WaiterKind) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            removeOwnerLocked(for: waiterID)
            let removed: Bool = switch kind {
            case .owning:
                owningWaiterIDs.remove(waiterID) != nil
            case .shared:
                sharedWaiterIDs.remove(waiterID) != nil
            }
            guard removed else { return false }
            return sharedWaiterIDs.isEmpty && owningWaiterIDs.isEmpty && deferredCancelRequested
        }

        func requestPathCancellation(ownerID: UUID?) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let ownerID {
                guard cancellationOwnerCounts[ownerID, default: 0] > 0 else {
                    return false
                }
                let hasOtherOwningWaiters = owningWaiterIDs.contains { ownerIDByWaiterID[$0] != ownerID }
                if !sharedWaiterIDs.isEmpty || hasOtherOwningWaiters {
                    deferredCancelRequested = true
                    return false
                }
                return true
            }
            if sharedWaiterIDs.isEmpty {
                return true
            }
            deferredCancelRequested = true
            return false
        }

        func hasDepartedOwningPresentation() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return hadOwningWaiter && owningWaiterIDs.isEmpty && deferredCancelRequested
        }

        func hasActiveWaiters() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !owningWaiterIDs.isEmpty || !sharedWaiterIDs.isEmpty
        }

        func markSharedDelivery() {
            lock.lock()
            deliveredRootToSharedCaller = true
            lock.unlock()
        }

        func hasDeliveredSharedRoot() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return deliveredRootToSharedCaller
        }
    }

    struct RootLoadFlight {
        let id: UUID
        let task: Task<WorkspaceRootRecord, Error>
        let completion: RootLoadFlightCompletion
        let waiterTracker: RootLoadFlightWaiterTracker
    }

    struct SessionWorktreeRootLifetimeKey: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    struct WatcherInfrastructureKey: Hashable {
        let rootID: UUID
        let lifetimeID: UUID
    }

    typealias ShownRootsSubject = CurrentValueSubject<[WorkspaceRootRecord], Never>

    struct WatcherPublisherAttachment {
        let subscription: WorkspaceFileSystemIngressCoordinator.Subscription
        private let cancellable: AnyCancellable

        init(subscription: WorkspaceFileSystemIngressCoordinator.Subscription, cancellable: AnyCancellable) {
            self.subscription = subscription
            self.cancellable = cancellable
        }

        func cancel() {
            cancellable.cancel()
        }
    }

    struct WatcherInfrastructureFlight {
        let id: UUID
        let task: Task<Void, Error>
    }

    struct SessionWorktreeOwnershipRecord {
        let bindingFingerprint: String
        let roots: [WorkspaceSessionWorktreeOwnedRoot]
        let pendingSeededRootIDs: [WorkspacePendingSeededRootID]
    }

    struct SessionWorktreeReservedLoadFlight {
        let ownerID: UUID
        let standardizedPath: String
        let flight: RootLoadFlight
    }

    #if DEBUG
        struct SessionWorktreeOrphanLoadCleanup {
            let ownerID: UUID
            let standardizedPath: String
            let task: Task<Void, Never>
        }
    #endif

    struct SessionWorktreeOwnershipRemoval {
        var ownedRoots: [WorkspaceSessionWorktreeOwnedRoot] = []
        var reservedLoadFlights: [SessionWorktreeReservedLoadFlight] = []
        var pendingSeededRootIDs: [WorkspacePendingSeededRootID] = []

        mutating func append(_ other: SessionWorktreeOwnershipRemoval) {
            ownedRoots.append(contentsOf: other.ownedRoots)
            reservedLoadFlights.append(contentsOf: other.reservedLoadFlights)
            pendingSeededRootIDs.append(contentsOf: other.pendingSeededRootIDs)
        }
    }

    final class RootLoadTaskWaitRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resolution: Result<WorkspaceRootRecord, Error>?
        private var continuation: CheckedContinuation<WorkspaceRootRecord, Error>?

        func value() async throws -> WorkspaceRootRecord {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let resolution {
                    lock.unlock()
                    continuation.resume(with: resolution)
                } else {
                    precondition(self.continuation == nil)
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func resolve(_ resolution: Result<WorkspaceRootRecord, Error>) {
            let continuation: CheckedContinuation<WorkspaceRootRecord, Error>?
            lock.lock()
            guard self.resolution == nil else {
                lock.unlock()
                return
            }
            self.resolution = resolution
            continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: resolution)
        }

        func cancel() {
            resolve(.failure(CancellationError()))
        }
    }

    final class WatcherInfrastructureTaskWaitRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resolution: Result<Void, Error>?
        private var continuation: CheckedContinuation<Void, Error>?

        func value() async throws {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let resolution {
                    lock.unlock()
                    continuation.resume(with: resolution)
                } else {
                    precondition(self.continuation == nil)
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func resolve(_ resolution: Result<Void, Error>) {
            let continuation: CheckedContinuation<Void, Error>?
            lock.lock()
            guard self.resolution == nil else {
                lock.unlock()
                return
            }
            self.resolution = resolution
            continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: resolution)
        }

        func cancel() {
            resolve(.failure(CancellationError()))
        }
    }

    enum CatalogInvalidationReason: String, Hashable {
        case fileSystemPublication = "file_system_publication"
        case rootLoad = "root_load"
        case rootUnload = "root_unload"
        case explicitMaterialization = "explicit_materialization"
        case managedFilePromotion = "managed_file_promotion"
        case catalogMutation = "catalog_mutation"
        case cacheCapacity = "cache_capacity"
        case shardRetentionReclaim = "shard_retention_reclaim"
    }

    final class PublicationInvalidationBatch {
        var topologyInvalidationRequested = false
        var affectedRootKinds = Set<WorkspaceRootKind>()
        var affectedRootIDs = Set<UUID>()
        var reasons = Set<CatalogInvalidationReason>()
        var searchContentInvalidations = WorkspaceSearchContentInvalidationBatch()
    }

    struct ScopedIngressBarrierTarget {
        let watcherAcceptedWatermark: FileSystemWatcherIngressMailbox.Watermark
        let acceptedServicePublicationSequence: UInt64

        func covers(_ other: ScopedIngressBarrierTarget) -> Bool {
            watcherAcceptedWatermark >= other.watcherAcceptedWatermark
                && acceptedServicePublicationSequence >= other.acceptedServicePublicationSequence
        }

        func merging(_ other: ScopedIngressBarrierTarget) -> ScopedIngressBarrierTarget {
            ScopedIngressBarrierTarget(
                watcherAcceptedWatermark: max(watcherAcceptedWatermark, other.watcherAcceptedWatermark),
                acceptedServicePublicationSequence: max(
                    acceptedServicePublicationSequence,
                    other.acceptedServicePublicationSequence
                )
            )
        }
    }

    struct ScopedIngressBarrierCompletedCut {
        let target: ScopedIngressBarrierTarget
        let sample: WorkspaceIngressBarrierSample
    }

    #if DEBUG
        struct ScopedIngressBarrierTaskOutput {
            let sample: WorkspaceIngressBarrierSample
            let completedAtNanoseconds: UInt64
        }
    #else
        typealias ScopedIngressBarrierTaskOutput = WorkspaceIngressBarrierSample
    #endif

    final class ScopedIngressBarrierJoin: @unchecked Sendable {
        private let lock = NSLock()
        private var isCompleted = false
        private var completedOutput: ScopedIngressBarrierTaskOutput?
        private var waiters: [UUID: CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>] = [:]

        func value() async -> ScopedIngressBarrierTaskOutput? {
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if Task.isCancelled {
                        lock.unlock()
                        continuation.resume(returning: nil)
                    } else if isCompleted {
                        let output = completedOutput
                        lock.unlock()
                        continuation.resume(returning: output)
                    } else {
                        waiters[waiterID] = continuation
                        lock.unlock()
                    }
                }
            } onCancel: {
                cancelWaiter(id: waiterID)
            }
        }

        func complete(with output: ScopedIngressBarrierTaskOutput?) {
            let continuations: [CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>]
            lock.lock()
            guard !isCompleted else {
                lock.unlock()
                return
            }
            isCompleted = true
            completedOutput = output
            continuations = Array(waiters.values)
            waiters.removeAll(keepingCapacity: false)
            lock.unlock()
            continuations.forEach { $0.resume(returning: output) }
        }

        private func cancelWaiter(id waiterID: UUID) {
            let continuation: CheckedContinuation<ScopedIngressBarrierTaskOutput?, Never>?
            lock.lock()
            continuation = waiters.removeValue(forKey: waiterID)
            lock.unlock()
            continuation?.resume(returning: nil)
        }
    }

    final class AppliedIngressTimeoutRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[WorkspaceIngressBarrierSample], Error>?
        private var pendingResult: Result<[WorkspaceIngressBarrierSample], Error>?
        private var operationTask: Task<Void, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var isResolved = false

        func install(continuation: CheckedContinuation<[WorkspaceIngressBarrierSample], Error>) {
            lock.lock()
            if let pendingResult {
                self.pendingResult = nil
                lock.unlock()
                continuation.resume(with: pendingResult)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func install(operationTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            lock.lock()
            if isResolved {
                lock.unlock()
                operationTask.cancel()
                timeoutTask.cancel()
                return
            }
            self.operationTask = operationTask
            self.timeoutTask = timeoutTask
            lock.unlock()
        }

        func resolve(_ result: Result<[WorkspaceIngressBarrierSample], Error>) {
            lock.lock()
            guard !isResolved else {
                lock.unlock()
                return
            }
            isResolved = true
            let continuation = continuation
            self.continuation = nil
            if continuation == nil {
                pendingResult = result
            }
            let operationTask = operationTask
            let timeoutTask = timeoutTask
            self.operationTask = nil
            self.timeoutTask = nil
            lock.unlock()

            operationTask?.cancel()
            timeoutTask?.cancel()
            continuation?.resume(with: result)
        }
    }

    final class ScopedIngressBarrierFlight {
        let token: UInt64
        let target: ScopedIngressBarrierTarget
        let join: ScopedIngressBarrierJoin
        var task: Task<Void, Never>?
        #if DEBUG
            let startedAtNanoseconds: UInt64
        #endif

        init(
            token: UInt64,
            target: ScopedIngressBarrierTarget,
            join: ScopedIngressBarrierJoin,
            startedAtNanoseconds: UInt64 = 0
        ) {
            self.token = token
            self.target = target
            self.join = join
            #if DEBUG
                self.startedAtNanoseconds = startedAtNanoseconds
            #endif
        }
    }

    final class ScopedIngressBarrierPendingFlight {
        var target: ScopedIngressBarrierTarget
        let join: ScopedIngressBarrierJoin
        #if DEBUG
            let enqueuedAtNanoseconds: UInt64
        #endif

        init(
            target: ScopedIngressBarrierTarget,
            join: ScopedIngressBarrierJoin,
            enqueuedAtNanoseconds: UInt64 = 0
        ) {
            self.target = target
            self.join = join
            #if DEBUG
                self.enqueuedAtNanoseconds = enqueuedAtNanoseconds
            #endif
        }
    }

    final class ScopedIngressBarrierRootFlightState {
        var active: ScopedIngressBarrierFlight?
        var pending: ScopedIngressBarrierPendingFlight?

        init(
            active: ScopedIngressBarrierFlight? = nil,
            pending: ScopedIngressBarrierPendingFlight? = nil
        ) {
            self.active = active
            self.pending = pending
        }
    }

    #if DEBUG
        struct ScopedIngressBarrierStats: Equatable {
            package let launchCount: Int
            package let joinCount: Int
            package let successorCount: Int
            package let coalescedSuccessorCount: Int
            package let noopCount: Int
        }

        package struct ScopedIngressBarrierDebugSnapshot: Equatable {
            package struct Active: Equatable {
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let ageMilliseconds: UInt64
            }

            package struct Pending: Equatable {
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let ageMilliseconds: UInt64
            }

            package struct Completed: Equatable {
                package let token: UInt64
                package let targetWatcherWatermark: UInt64
                package let targetServicePublicationSequence: UInt64
                package let publishedServicePublicationSequence: UInt64
                package let appliedServicePublicationSequence: UInt64
                package let appliedWatcherWatermark: UInt64
                package let durationMilliseconds: UInt64
            }

            package let launchCount: Int
            package let joinCount: Int
            package let successorCount: Int
            package let coalescedSuccessorCount: Int
            package let completionCount: Int
            package let noopCount: Int
            package let totalWaitMilliseconds: UInt64
            package let maxWaitMilliseconds: UInt64
            package let active: Active?
            package let pending: Pending?
            package let lastCompleted: Completed?
        }

        package struct PublicationInvalidationDebugSample: Equatable {
            package let servicePublicationSequence: UInt64
            package let watcherAcceptedWatermark: UInt64?
            package let preparedDeltaCount: Int
            package let topologyInvalidationCount: Int
            package let catalogGenerationAdvanceCount: Int
            package let searchCatalogCacheClearCount: Int
            package let pathWorkerInvalidationRequestCount: Int
            package let contentInvalidationCount: Int
            package let distinctContentKeyCount: Int
            package let decodedCacheInvalidationRequestCount: Int
            package let appliedIndexEventYieldCount: Int
        }

        package struct PublicationInvalidationHistoryDebugSnapshot: Equatable {
            package let retainedSampleLimit: Int
            package let totalObservedPublicationCount: Int
            package let droppedPublicationSampleCount: Int
            package let samples: [PublicationInvalidationDebugSample]
        }

        package struct CatalogInvalidationDebugEvent: Equatable {
            package let sequence: UInt64
            package let reasons: [String]
            package let affectedRootIDs: [UUID]
            package let affectedRootKinds: [String]
            package let evictedScopes: [String]
        }

        package struct CatalogRebuildDebugSnapshot: Equatable {
            package let rebuildCount: Int
            package let filterMicroseconds: UInt64
            package let sortMicroseconds: UInt64
            let fileSortMicroseconds: UInt64
            let folderSortMicroseconds: UInt64
            let sortResidualMicroseconds: UInt64
            let sortReconciliationDeltaMicroseconds: Int64
            let sortInvocationCount: Int
            let sortFileInputCount: Int
            let sortFolderInputCount: Int
            package let materializationMicroseconds: UInt64
            let pathIndexKeyMicroseconds: UInt64
            let pathIndexConstructionMicroseconds: UInt64
            let compositionCacheResidualMicroseconds: UInt64
            package let totalMicroseconds: UInt64
            package let lastFileCount: Int
            package let lastRootCount: Int
        }

    #endif

    enum ExplicitDiskLookupCandidatesResult {
        case candidates([(rootID: UUID, relativePath: String)])
        case ambiguousAlias
    }

    struct RootIndexBuffers {
        var foldersByID: [UUID: WorkspaceFolderRecord] = [:]
        var filesByID: [UUID: WorkspaceFileRecord] = [:]
        var folderIDsByStandardizedFullPath: [String: UUID] = [:]
        var fileIDsByStandardizedFullPath: [String: UUID] = [:]
    }

    struct RootCatalogCanonicalConfigurationIdentity: Hashable {
        let canonicalPath: String
        let loadConfiguration: RootLoadConfiguration
    }

    struct RootCatalogShardKey: Hashable {
        let canonicalConfigurationIdentity: RootCatalogCanonicalConfigurationIdentity
        let rootID: UUID
        let lifetimeID: UUID
        let topologyGeneration: UInt64
    }

    final class RootCatalogShard: @unchecked Sendable {
        let key: RootCatalogShardKey
        let root: WorkspaceRootRecord
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let entries: [WorkspaceSearchCatalogEntry]
        let pathSearchIndex: WorkspaceSearchRootPathIndex?
        let appliedIndexGeneration: UInt64

        var folderCount: Int {
            folders.count
        }

        init(
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord,
            files: [WorkspaceFileRecord],
            folders: [WorkspaceFolderRecord],
            entries: [WorkspaceSearchCatalogEntry],
            pathSearchIndex: WorkspaceSearchRootPathIndex?,
            appliedIndexGeneration: UInt64
        ) {
            self.key = key
            self.root = root
            self.files = files
            self.folders = folders
            self.entries = entries
            self.pathSearchIndex = pathSearchIndex
            self.appliedIndexGeneration = appliedIndexGeneration
        }

        init(
            projectionNeutralRetagging source: RootCatalogShard,
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord
        ) {
            precondition(key.rootID == source.key.rootID)
            precondition(key.lifetimeID == source.key.lifetimeID)
            precondition(key.canonicalConfigurationIdentity == source.key.canonicalConfigurationIdentity)
            precondition(source.key.topologyGeneration != UInt64.max)
            precondition(key.topologyGeneration == source.key.topologyGeneration + 1)
            precondition(root.id == key.rootID)
            precondition(root.standardizedFullPath == key.canonicalConfigurationIdentity.canonicalPath)

            self.key = key
            self.root = root
            files = source.files
            folders = source.folders
            entries = source.entries
            pathSearchIndex = source.pathSearchIndex?.applyingPatch(
                identity: WorkspaceSearchRootPathIndexIdentity(
                    rootID: key.rootID,
                    lifetimeID: key.lifetimeID,
                    topologyGeneration: key.topologyGeneration
                ),
                entries: source.entries,
                changedFileIDs: []
            )
            appliedIndexGeneration = source.appliedIndexGeneration
        }

        /// Reuses all full-root array/index buffers via Swift COW when an applied-index
        /// batch produces zero logical mutations (empty or byte-identical records).
        init(
            zeroMutationRetagging source: RootCatalogShard,
            key: RootCatalogShardKey,
            root: WorkspaceRootRecord,
            appliedIndexGeneration: UInt64
        ) {
            precondition(key.rootID == source.key.rootID)
            precondition(key.lifetimeID == source.key.lifetimeID)
            precondition(key.canonicalConfigurationIdentity == source.key.canonicalConfigurationIdentity)
            precondition(root.id == key.rootID)
            precondition(root.standardizedFullPath == key.canonicalConfigurationIdentity.canonicalPath)

            self.key = key
            self.root = root
            files = source.files
            folders = source.folders
            entries = source.entries
            if key.topologyGeneration == source.key.topologyGeneration {
                pathSearchIndex = source.pathSearchIndex
            } else {
                pathSearchIndex = source.pathSearchIndex?.applyingPatch(
                    identity: WorkspaceSearchRootPathIndexIdentity(
                        rootID: key.rootID,
                        lifetimeID: key.lifetimeID,
                        topologyGeneration: key.topologyGeneration
                    ),
                    entries: source.entries,
                    changedFileIDs: []
                )
            }
            self.appliedIndexGeneration = appliedIndexGeneration
        }
    }

    struct PreparedRootCatalogShardBatch {
        let shards: [RootCatalogShard]
        let isFullyPublished: Bool
    }

    final class WeakRootCatalogShardReference {
        weak var shard: RootCatalogShard?

        init(_ shard: RootCatalogShard) {
            self.shard = shard
        }
    }

    struct RootCatalogMergeCursor {
        let shardIndex: Int
        let elementIndex: Int
    }

    struct AuthoritativeCatalogComponents {
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let entries: [WorkspaceSearchCatalogEntry]
    }

    struct RootCatalogShardDeltaState {
        let lifetimeID: UUID
        var lastAppliedIndexGeneration: UInt64
        var isDirty: Bool
        let capability: WorkspaceSearchCatalogAccessRequirement
    }

    enum RootCatalogShardBuildKind {
        case patch
        case authoritative
        case promotion
    }

    struct RootCatalogShardBuilderOutput {
        let files: [WorkspaceFileRecord]
        let folders: [WorkspaceFolderRecord]
        let logicalMutationCount: Int
        let pathIndexChangedFileIDs: Set<UUID>
        #if DEBUG
            var work = RootCatalogPatchWork()
        #endif
    }

    #if DEBUG
        /// Actual merge work, not elapsed time. Flat immutable arrays require linear visits;
        /// only replacement records may be sorted. Kept local to each build (no global counters).
        struct RootCatalogPatchWork {
            var fileBufferMaterializations = 0
            var fileVisits = 0
            var folderVisits = 0
            var fileComparisons = 0
            var folderComparisons = 0
            var sortedFileCount = 0
            var sortedFolderCount = 0
        }
    #endif

    struct SearchCatalogRootDependency: Hashable {
        let canonicalIdentity: String
        let rootID: UUID
        let lifetimeID: UUID
        let generation: UInt64
    }

    enum SearchCatalogSnapshotValidationToken: Hashable {
        case staticScope(generation: UInt64)
        case sessionBound(
            logicalRootPaths: [String],
            physicalRootPaths: [String],
            dependencies: [SearchCatalogRootDependency]
        )
    }

    struct SearchCatalogSnapshotCacheEntry {
        let validationToken: SearchCatalogSnapshotValidationToken
        let capability: WorkspaceSearchCatalogAccessRequirement
        let snapshot: WorkspaceSearchCatalogSnapshot
        /// Identity only: the snapshot's generation lease already owns these shards.
        let leasedShardIdentitiesByRootID: [UUID: ObjectIdentifier]
        var lastAccessSequence: UInt64
    }

    struct SessionCatalogGenerationState {
        let validationToken: SearchCatalogSnapshotValidationToken
        let generation: UInt64
        var lastAccessSequence: UInt64
    }

    struct StaticPathMatchSnapshotCacheEntry {
        let snapshot: StaticPathMatchData
        var lastAccessSequence: UInt64
    }
}
