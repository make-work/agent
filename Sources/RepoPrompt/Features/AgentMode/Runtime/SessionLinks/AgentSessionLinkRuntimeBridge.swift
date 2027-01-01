import AppKit
import Combine
import Foundation
import os
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptPersistence
import RepoPromptSettingsCore

// MARK: - Bridge

/// MainActor bridge between live window/tab/session bindings and the process-wide
/// `DomainAgentSessionLinkAuthority`.
///
/// Responsibilities:
/// - Map live bindings to exact domain endpoint identities.
/// - Seed the first inbound link **synchronously** before activation returns, so `poll` can never
///   race an uninitialized active link.
/// - Own one retained serial publication chain per observed target with a monotonically increasing
///   source publication sequence, so a late MainActor task can never regress status.
/// - Revoke eagerly on every lifecycle seam and lazily on every identity revalidation.
/// - Refetch and publish both endpoints' UI projections from authority change events.
@AgentSessionActor
final class AgentSessionLinkRuntimeBridge {
    typealias DurableIntentPolicy = AgentSessionLinkDurableIntentPolicy
    typealias AuthorizationFailure = AgentSessionLinkAuthorizationFailure
    typealias AttentionObserverCandidate = AgentSessionLinkAttentionObserverCandidate
    typealias AttentionRequestDisposition = AgentSessionLinkAttentionRequestDisposition
    typealias SendRejection = AgentSessionLinkSendRejection
    typealias SendOutcome = AgentSessionLinkSendOutcome
    typealias StopOutcome = AgentSessionLinkStopOutcome
    typealias QueueOutcome = AgentSessionLinkQueueOutcome

    /// The same immutable authority reference used to construct `shared`. Pure membership
    /// queries can reach its actor directly without a presentation/MainActor forwarding hop.
    nonisolated static let sharedLinkAuthority = AppDomainRuntimeComposition.shared.runtime.agentSessionLinkAuthority
    nonisolated static let sharedPresentation = AgentSessionLinkPresentation()
    nonisolated static let sharedParkedReferences = AgentSessionOversightParkedReferenceIndex()
    static let shared = AgentSessionLinkRuntimeBridge(
        authority: sharedLinkAuthority,
        delegationScopes: DelegationScopeRuntime(
            persistenceMode: AppLaunchConfiguration.isUnitTestProcess ? .ephemeral : .requiresStore,
            presentation: sharedPresentation
        ),
        parkedReferences: sharedParkedReferences
    )

    let readOnlyApprovalState = ReadOnlyApprovalState()

    var restorePerfRecorder: any WorkspaceRestorePerfRecording

    func installRestorePerfRecorder(_ recorder: any WorkspaceRestorePerfRecording) {
        restorePerfRecorder = recorder
        launchCoordinator?.installRestorePerfRecorder(recorder)
    }

    /// One observed target: its exact endpoint incarnation, its retained observation, and the tail of
    /// its serial publication chain.
    typealias ProjectionRefreshScope = AgentSessionLinkProjectionRefreshScope
    typealias TargetPublicationFrame = AgentSessionLinkTargetPublicationFrame
    typealias TargetPublicationChain = AgentSessionLinkTargetPublicationChain
    typealias MonitorSeenRecord = AgentSessionLinkMonitorSeenRecord
    typealias LaneCreationActivationBasis = AgentSessionLinkLaneCreationActivationBasis
    typealias LaneCreationCallerBasis = AgentSessionLinkLaneCreationCallerBasis
    typealias AddEndpointExpectations = AgentSessionLinkAddEndpointExpectations
    typealias EstablishmentKey = AgentSessionLinkEstablishmentKey
    typealias ReferenceBookkeeping = AgentSessionLinkReferenceBookkeeping
    typealias IntentContinuityLookup = AgentSessionLinkIntentContinuityLookup
    typealias EstablishmentResult = AgentSessionLinkEstablishmentResult
    typealias PairRetirementLane = AgentSessionLinkPairRetirementLane
    typealias PairEstablishmentLane = AgentSessionLinkPairEstablishmentLane
    typealias TransactionSettlementGate = AgentSessionLinkTransactionSettlementGate

    /// `NSWindow` for a logical window ID through the installed host — nil when absent or no host.
    func agentSessionLinkSheetWindow(windowID: Int?) -> NSWindow? {
        guard let windowID else { return nil }
        return host?.agentSessionLinkSheetWindow(windowID: windowID)
    }

    let authority: DomainAgentSessionLinkAuthority
    let parkedReferences: AgentSessionOversightParkedReferenceIndex
    let turnBudget = AgentSessionLinkTurnBudgetCoordinator()
    var localInputGenerations: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
    var localInputReleaseTasks: [DomainAgentSessionLinkEndpointIdentity: Task<Void, Never>] = [:]
    private(set) weak var host: AgentSessionLinkEndpointHost?
    var creatorNames = AgentSessionCreatorNames()

    /// Settles UI-only name changes at the source owner; no authority or candidate sweep on rename.
    func noteCreatorNameSourceChanged(windowID: Int, sources: [UUID: AgentSessionCreatorNames.Source]) {
        guard !isFrozenForTermination else { return }
        let previous = creatorNames.snapshot
        creatorNames.update(windowID: windowID, sources: sources)
        guard previous != creatorNames.snapshot else { return }
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
        publishLinkPresentation()
        // Every live target menu can include this name among linked/available peers. Repaint from
        // cached membership in the existing coalesced UI-only lane, never the authoritative lane.
        requestMonitorProjectionRefresh(forExactObserverEndpoints: creatorNames.liveEndpoints.intersection(menuCatalog?.endpoints ?? []))
        notifyCandidateAvailabilityChanged()
    }

    /// Titles already belong to the observation snapshot. Reuse its exact publication chain so
    /// the next passive batch can name the lane without rewriting any existing transcript row.
    func noteCanonicalOversightTitlesChanged(_ endpoints: Set<DomainAgentSessionLinkEndpointIdentity>) {
        guard !isFrozenForTermination, let host else { return }
        for endpoint in endpoints {
            guard let chain = chains[endpoint.sessionID], chain.endpoint == endpoint,
                  let candidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else { continue }
            publishTargetSnapshot(endpoint: endpoint, originatingChain: chain, lookup: .resolved(candidate))
        }
    }

    func settleCreatorNames(_ candidates: [AgentSessionLinkEndpointCandidate]) {
        creatorNames.replaceLive(candidates.filter {
            !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: $0.sessionID)
        })
        host?.agentSessionLinkPublishCreatorNames(creatorNames.snapshot)
        publishLinkPresentation()
    }

    /// Delegation-scope state (an authority *input* to oversight; it owns none of the four owners'
    /// responsibilities). Like `intentStore`, its durable store is installed by app composition.
    let delegationScopes: DelegationScopeRuntime
    var scopedLinkConsentInstalled = false

    func ensureScopedLinkConsent() async -> Bool {
        await AgentSessionLinkPeerCommunication.ensureScopedLinkConsent(bridge: self)
    }

    /// Durable worktree ownership for delegated worktree creation/release; installed at launch.
    let worktreeOwnership = WorktreeOwnershipStore()
    /// The single shared administration service behind `session_admin` and future UI dispatchers.
    private(set) lazy var sessionAdministration = AgentSessionAdministrationCore.makeProduction(
        scopes: delegationScopes,
        worktreeOwnership: worktreeOwnership
    )
    /// `session_admin`'s entry point: filters, preview, idempotency, undo, and apply-on-approval over
    /// `sessionAdministration`, which keeps the single authority check. Registers the organizing ops
    /// and the structure/lifecycle/worktree ops.
    private(set) lazy var sessionAdministrationFrontDoor: AgentSessionAdministrationFrontDoor = {
        let frontDoor = AgentSessionAdministrationFrontDoor.production(
            core: sessionAdministration,
            scopes: delegationScopes,
            workspaceLocations: HistoryWorkspaceLocationResolver(workspaceStore: {
                AppDomainRuntimeComposition.shared.runtime.workspaceStore
            })
        )
        frontDoor.registerStructureHandlers(
            scopes: delegationScopes, worktreeOwnership: worktreeOwnership,
            structureHost: SessionAdminWindowsStructureHost(bridge: { [unowned self] in self })
        )
        return frontDoor
    }()

    /// Read-only oversight inventory for `session_admin links`/`tree`: every live link plus every
    /// durable intent. Authority over any of them is decided elsewhere; unlinking still goes through
    /// `stopMonitorLink`, so the link authority stays the sole owner of link lifecycle.
    func oversightInventory(includeLocation: Bool = true) async -> (
        live: [DomainAgentSessionLinkInventoryItem],
        persisted: [AgentSessionOversightIntent]
    ) {
        // Every live link's observer is a tracked observer endpoint or a current candidate.
        let observers = Set(knownObserverEndpoints.map(\.sessionID))
            .union(host?.agentSessionLinkCandidates(includeLocation: includeLocation).map(\.sessionID) ?? [])
        let live = await authority.linkItems(forObservers: observers)
        let persisted = await intentStore?.allIntents() ?? []
        return (live.filter { $0.level != .messages }, persisted)
    }

    func unsavedRemovals(touching sessionID: UUID) async -> [AgentSessionOversightIntent] {
        await intentStore?.unsavedRemovals(touching: sessionID) ?? []
    }

    /// Durable oversight intent, installed by app composition.
    ///
    /// Deliberately not constructed here. The bridge is a process singleton, so a self-bootstrapping
    /// store would perform production Application Support I/O inside every focused test that builds a
    /// bridge. Until one is installed, Add and Stop still linearize by pair but persist nothing.
    private(set) var intentStore: AgentSessionOversightIntentStore?
    private var didFinishInitialIntentLoad = false
    private var didSeedLaunchEntries = false
    /// Bounded automatic reauthorization of the launch snapshot. Created lazily so a bridge with no
    /// durable layer never allocates one.
    private(set) var launchCoordinator: AgentSessionOversightLaunchCoordinator?
    var launchPreparedTargetIDs: Set<UUID> = []
    weak var launchPreparationWindowHost: (any PreparedAgentSessionRuntimeRegistry)?
    #if DEBUG
        var test_overseeWatchTimeout: (@AgentSessionActor (Int) -> TimeInterval)?
        var test_activeOverseeWatches = 0
    #endif
    /// The single process-wide durable-oversight level every window renders.
    var persistencePresentation = AgentSessionOversightPersistencePresentation.noDurableLayer
    private nonisolated let terminationFreezeLock = OSAllocatedUnfairLock(initialState: false)
    private var didCompleteTerminationFreezeCleanup = false

    /// Termination freeze, readable from any thread without crossing an actor boundary.
    nonisolated var isFrozenForTermination: Bool {
        terminationFreezeLock.withLock { $0 }
    }

    @discardableResult
    nonisolated func latchFreezeForTermination() -> Bool {
        terminationFreezeLock.withLock { frozen in
            guard !frozen else { return false }
            frozen = true
            return true
        }
    }

    /// Any-thread synchronous quit freeze (e.g. `AppDelegate`); schedules actor-side teardown.
    nonisolated func freezeSendsForTermination() {
        guard latchFreezeForTermination() else { return }
        Task { [weak self] in await self?.completeTerminationFreezeCleanup() }
    }

    /// Synchronous freeze. Idempotent, and safe to call from `applicationWillTerminate`.
    func freezeForTermination() {
        _ = latchFreezeForTermination()
        completeTerminationFreezeCleanup()
    }

    private func completeTerminationFreezeCleanup() {
        guard !didCompleteTerminationFreezeCleanup else { return }
        didCompleteTerminationFreezeCleanup = true
        ServerNetworkManager.catalogAdvertisementDidChange()
        let mayRestoreScopes = delegationScopes.availability == .ready
            && AgentSessionDeletionRegistry.shared.freezeNewDeletionAdmissionForTermination()
        delegationScopes.freezeForTermination(allowRestoration: mayRestoreScopes)
        pendingMonitorTargetEndpoints.removeAll()
        pendingMonitorObserverEndpoints.removeAll()
        monitorSeenByReference.removeAll()
        menuCatalog = nil
        sidebarObserverIndex = nil
        projectedEndpoints.removeAll()
        cachedMessagesPeersByEndpoint.removeAll()
        discardPendingSendsForTermination()
        passiveNoticesByObserver.removeAll()
        monitorProjectionRefreshTask?.cancel()
        launchCoordinator?.freeze()
        establishmentTasks.values.forEach { $0.cancel() }
        laneCreationTasks.values.forEach { $0.task.cancel() }
        laneCreationTasks.removeAll()
        publishLinkPresentation()
    }

    /// Bridge-registered pre-freeze transactions. Bounded settlement waits only for these.
    var registeredTransactionIDs: Set<UUID> = []
    /// Resumed by whichever of "last transaction finished" and "deadline elapsed" happens first.
    /// Both branches run on MainActor, so nilling it here is a sufficient one-shot guard.
    var intentSettlementContinuation: CheckedContinuation<Bool, Never>?
    /// In-flight fresh establishments. Same-key callers join rather than racing a second reservation.
    var establishmentTasks: [EstablishmentKey: Task<EstablishmentResult, Never>] = [:]
    struct LaneCreationKey: Hashable {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let idempotencyKey: String
    }

    struct LaneCreationEntry {
        let id: UUID
        let digest: String
        let task: Task<AgentSessionLaneCreateReceipt, Never>
    }

    var laneCreationTasks: [LaneCreationKey: LaneCreationEntry] = [:]
    /// Only successfully linked creations have replayable terminal receipts.
    var laneCreationReceipts: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// An allocated but unlinked lane spends its key permanently; retrying must not allocate again.
    /// A user may recover the retained ordinary session through the normal link flow.
    var laneCreationTombstones: [LaneCreationKey: (digest: String, receipt: AgentSessionLaneCreateReceipt)] = [:]
    /// Creator-scoped admission tickets. A settled target is the same slot as its active grant.
    enum LaneCreationReservation { case pending, session(UUID) }
    var laneCreationCapReservations: [UUID: [UUID: LaneCreationReservation]] = [:]
    /// Versions reservations and exact activation-backed task membership, including outer compensation gaps.
    var laneCreationCapGeneration: [UUID: UInt64] = [:]
    var retiringTargets: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// One retirement lane per pair. Every durable removal for a pair — user Stop, launch
    /// retirement, and cleanup retry alike — runs in it, and an Add holds it across its own insert,
    /// so a stale cleanup can never commit between the reassertion and the state change that would
    /// have retired it.
    var pairRetirementBarriers: [AgentSessionOversightIntent: PairRetirementLane] = [:]
    /// Invalidated synchronously before any pair mutation can cross the intent-store actor.
    var launchDemandIDs: [AgentSessionOversightIntent: UUID] = [:]
    /// Adds and restoration are serialized by semantic UUID pair across preflight, durable assertion,
    /// establishment, and compensation. This is distinct from the retirement lane so Stop can still
    /// settle an in-flight establishment without deadlocking its rollback.
    var pairEstablishmentBarriers: [AgentSessionOversightIntent: PairEstablishmentLane] = [:]
    var bookkeepingByReference = AgentSessionLinkBookkeepingStore()
    var lastPublishedCommunicationSurfaceByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPeerCommunication.SurfaceStamp] = [:]
    #if DEBUG
        var test_afterListPeersAuthorityRead: (@AgentSessionActor () async -> Void)?
    #endif
    /// Process-memory, observer-local unread baselines. Never persisted and never agent-visible.
    var monitorSeenByReference: [DomainAgentSessionLinkReference: MonitorSeenRecord] = [:]

    /// Lane status-change queues, one per **exact observer incarnation**.
    ///
    /// Created automatically for any observer that resolves at least one direct outbound target, and
    /// dropped again after one terminal empty snapshot when its last link goes away. Keyed by
    /// endpoint rather than session UUID so a rebound or re-added observer baselines fresh instead
    /// of resuming a backlog its previous incarnation collected under authority it no longer holds.
    var passiveNoticesByObserver:
        [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkPassiveStatusNotices] = [:]
    /// Read-only exact-incarnation count. No reducer, publication or receipt is created by a read.
    func pendingAttentionOccurrenceCount(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Int {
        passiveNoticesByObserver[endpoint]?.pendingAttentionOccurrenceCount ?? 0
    }

    var chains: [UUID: TargetPublicationChain] = [:]
    /// Never reset per target record. A re-installed chain therefore continues above any high-water
    /// mark a previous incarnation left behind, so its first publication is never rejected as stale.
    var nextSourcePublicationSequenceBySession: [UUID: UInt64] = [:]
    /// Endpoint incarnations this bridge has activated links for, split by the role they played.
    ///
    /// Eager lifecycle hooks can always be missed, so every projection refresh sweeps these against
    /// the live candidate set and revokes anything that no longer exists byte-for-byte. Splitting the
    /// sets keeps the revocation reason accurate at each end of the link.
    var knownObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var knownTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Lifecycle coverage only. These endpoints imply neither role nor live rights.
    var knownMessagesEndpoints = AgentSessionLinkIndexedEndpointSet()
    var cachedMessagesPeersByEndpoint: [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkMessagesPeer]] = [:] {
        didSet { syncSidebarOversightMetadataToPresentation() }
    }

    let communicationRevisionStore = AgentSessionLinkCommunicationRevisionStore()
    /// Last snapshot accepted for each observed target.
    ///
    /// `@Published` inputs replay their current value to every new subscriber, so installing an
    /// observation immediately produces a burst of identical rebuilds. Publishing those would advance
    /// the authority's `change_sequence` and wake waiters for a state that never changed.
    var lastPublishedSnapshotBySession: [UUID: DomainAgentSessionObservationSnapshot] = [:]
    let pendingSendState = PendingSendState()
    /// Injected so the bridge never imports the MCP connection actor in tests.
    let toolAdvertisementInvalidator: @Sendable (UUID) async -> Void
    /// Reconciliation clock for status-edge timestamps. Injected so a test can assert that the
    /// stamped time is the status edge rather than render time.
    let now: @Sendable () -> Date
    let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var changeFeedTask: Task<Void, Never>?
    var refreshTask: Task<Void, Never>?
    /// Derived UI inputs only. The coalesced authoritative refresh lane is the sole installer.
    var menuCatalog: DomainAgentSessionLinkPresentationSnapshot?
    /// UI-only observer census shared by closed rows, never consulted by authority or Add.
    /// Invalidation contract: every eligibility OR existence input must synchronously emit a
    /// candidate-readiness change after mutation, or advance the authority revision. This includes
    /// durable binding/incarnation, hydration, parentage, MCP control/origin, role policy, binding
    /// transitions, deletion, closing windows and live-session removal. An async teardown hop or
    /// a pre-mutation notification cannot substitute for the post-mutation presentation fence.
    struct SidebarObserverIndex {
        let authorityRevision: UInt64
        let eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
        let eligibleCountBySession: [UUID: Int]
    }

    var sidebarObserverIndex: SidebarObserverIndex?
    var projectedEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var candidateAvailabilityNotificationPending = false
    /// Collapses readiness bursts into one queued settle.
    var candidatePresentationRefreshPending = false
    var pendingRefreshScope: ProjectionRefreshScope?
    /// Exact target incarnations whose effective location label changed and whose observers still
    /// have to be repainted. Coalesced: a burst of worktree/branch/workspace edits costs one pass.
    var pendingMonitorTargetEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Exact observers already known to need a presentation-only projection repaint for location,
    /// Seen, settings, sidebar-menu eligibility, or observer-role presentation.
    var pendingMonitorObserverEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    var monitorProjectionRefreshTask: Task<Void, Never>?
    private var bindingChangeObserver: AgentSessionLinkNotificationObserverToken?
    private var communicationAvailability: AnyCancellable?
    var communicationToolEnabled: @AgentSessionActor () -> Bool = {
        W25WorkflowAvailability.isToolEnabledSync(MCPWindowToolName.agentSessionLink)
    }

    private var continuityChangeObserver: AgentSessionLinkNotificationObserverToken?

    #if DEBUG
        var test_afterPresentationSnapshot: (@AgentSessionActor () async -> Void)?
        var test_beforePassiveObservationSnapshot: (@AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        var test_afterPassiveObservationSnapshot: (@AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) async -> Void)?
        var test_onPassiveSample: (@AgentSessionActor (AgentSessionLinkPassiveStatusNotices.Sample) -> Void)?

        func test_pairedRunStatus(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentSessionLinkPassiveStatusNotices.Status? {
            guard let envelope = await authority.observationSnapshot(forTargetEndpoint: endpoint) else { return nil }
            return .init(envelope.snapshot.status)
        }

        func test_pairedRunFacts(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentRunQuietFacts? {
            await authority.observationSnapshot(forTargetEndpoint: endpoint)?.runFacts
        }

        /// Deterministic completion supersession; no production suspension is added.
        var test_afterTargetPublicationAcceptance: (@AgentSessionActor (UInt64) async -> Void)?
        /// Opt-in whole facts-only fanout wall duration, including actor hops and coalescer wait.
        var test_onFactsFanout: (@AgentSessionActor (Duration) -> Void)?

        var test_afterMonitorProjection: (@AgentSessionActor () async -> Void)?
        /// Fault injection for native tracking tests: hide coherent UI inputs without installing
        /// another catalog or blocking AppKit's nested run loop on an async authority turn.
        var test_menuCatalogUnavailable = false {
            didSet { syncSidebarOversightMetadataToPresentation() }
        }

        /// True while any candidate-presentation work is queued or a sibling task (monitor
        /// repaint, availability notification) is still outstanding.
        private var test_presentationRefreshUnsettled: Bool {
            candidatePresentationRefreshPending
                || monitorProjectionRefreshTask != nil || candidateAvailabilityNotificationPending
        }

        /// Polls until presentation work is quiescent; returns false once `maxYields` polls are
        /// spent. Polls also elapse while the monitor lane awaits the authority actor, so a bounded
        /// call measures scheduling opportunities, not progress — keep budgets generous.
        func test_drainPresentationPipelines(maxYields: Int) async -> Bool {
            var remainingYields = maxYields
            while test_presentationRefreshUnsettled {
                guard remainingYields > 0 else { return false }
                remainingYields -= 1
                await Task.yield()
            }
            return true
        }

        @discardableResult
        func test_settleCandidateAvailabilityNotifications(maxYields: Int = .max) async -> Bool {
            await test_drainPresentationPipelines(maxYields: maxYields)
        }

        func test_enqueueProjectionRefresh(sessionIDs: Set<UUID>) {
            let scope = ProjectionRefreshScope.sessions(sessionIDs)
            pendingRefreshScope = pendingRefreshScope?.merged(with: scope) ?? scope
        }

        /// Runs after the terminal survivor authority hop, before release to the observer.
        var test_afterTerminalWaitSurvivorAuthorityValidation: (@AgentSessionActor () -> Void)?
        /// Parks managed prompt projection after authority validation and before release.
        var test_afterManagedObservationAuthorityValidation: (@AgentSessionActor () async -> Void)?
        /// Deterministic interleaving seam after authority revocation and before durable cleanup enters
        /// the pair lane. Tests use it to reassert the same token in the exact stale-owner window.
        var test_beforeSynchronousSeed: (@AgentSessionActor () -> Void)?

        var test_beforeDurableIntentSettlement: (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        var test_beforeLaunchAuditRevocation: (@AgentSessionActor () async -> Void)?
        var test_afterDurableIntentRemoval: (@AgentSessionActor () async -> Void)?
        var test_afterStopAdmission: (@AgentSessionActor () async -> Void)?
        /// Deterministic interleaving seam after activation is live and bookkeeping is installed, but
        /// before the post-activation deletion/token fence.
        var test_afterActivationBeforeDeletionFence: (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        /// Deterministic interleaving seam after a fresh authority reservation is owned by this
        /// transaction, but before its final live-candidate checks and activation.
        var test_afterReservationBeforeActivation:
            (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        /// Pauses retirement after its fenced relationship snapshot but before Stop.
        var test_afterRetireRelationshipPrecheck: (@AgentSessionActor () async -> Void)?
        /// Pauses after authorization but before the target fence and relationship snapshot.
        var test_afterRetireAuthorizationBeforeFence: (@AgentSessionActor () async -> Void)?
        /// Holds a claimed key before its first admission hop; replays must join this task.
        var test_afterLaneCreationClaim: (@AgentSessionActor () async -> Void)?
        /// Parks bootstrap after route success, before its terminal no-link authority sample.
        var test_afterBootstrapRouteValidation: (@AgentSessionActor () async -> Void)?
        var test_afterTargetedLink: (@AgentSessionActor () async -> Void)?
        var test_afterTargetedDelivery: (@AgentSessionActor () async -> Void)?
        var test_beforeIntentBootstrap: (@AgentSessionActor () -> Void)?
        /// Signals a linked-basis creation waiting for an exact bootstrap establishment to settle.
        var test_beforeLaneCreationBootstrapSettlement: (@AgentSessionActor () -> Void)?
        /// Emulates scheduling delay before the independent-grant actor hop and before its returned
        /// value is consumed. Tests retain the real authority sample; neither seam replaces it.
        var test_beforeLaneCreationIndependentGrantSample: (@AgentSessionActor (Set<DomainAgentSessionLinkEndpointIdentity>) async -> Void)?
        var test_afterLaneCreationIndependentGrantSample: (@AgentSessionActor (DomainAgentSessionLinkGrant?) async -> Void)?
        var test_afterLaneCapInventoryBeforeRevision: (@AgentSessionActor () async -> Void)?
        /// Emulates scheduling delay at the final cap-admission caller authorization hop.
        var test_beforeLaneCapCallerValidation: (@AgentSessionActor () async -> Void)?
        var test_afterAddInsertionBeforeEstablishment: (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        /// Deterministic interleaving seam inside the pair retirement lane, after persistence admission
        /// and the Add's own precondition hops, immediately before the final pre-insert fence.
        var test_beforeDurableAddInsert: (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        /// Parks the exact entry owner after its mutation, before outer compensation/cap release.
        var test_afterActivationBackedEstablishmentMutation: (@AgentSessionActor (AgentSessionOversightIntent, Bool) async -> Void)?
        /// Signals that an Add is waiting behind another complete establishment for the same
        /// semantic UUID pair. Tests use it instead of timing assumptions.
        var test_beforePairEstablishmentWait:
            (@AgentSessionActor (AgentSessionOversightIntent) async -> Void)?
        /// Suspends Seen's final lease validation so tests can advance live endpoint state before the
        /// post-validation synchronous commit.
        var test_duringFinalSeenLeaseValidation: (@AgentSessionActor () async -> Void)?
        /// Observes only the domain operation selected for Seen authorization.
        var test_observeSeenAuthorizationOperation:
            (@AgentSessionActor (DomainAgentSessionTargetOperation) -> Void)?
    #endif

    init(
        authority: DomainAgentSessionLinkAuthority,
        host: AgentSessionLinkEndpointHost? = nil,
        toolAdvertisementInvalidator: @escaping @Sendable (UUID) async -> Void = { sessionID in
            await ServerNetworkManager.shared.notifyToolListChangedForAgentSession(sessionID)
        },
        now: @escaping @Sendable () -> Date = { Date() },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        delegationScopes: DelegationScopeRuntime? = nil,
        parkedReferences: AgentSessionOversightParkedReferenceIndex = .init()
    ) {
        self.delegationScopes = delegationScopes ?? DelegationScopeRuntime(
            persistenceMode: AppLaunchConfiguration.isUnitTestProcess ? .ephemeral : .requiresStore
        )
        self.parkedReferences = parkedReferences
        self.restorePerfRecorder = restorePerfRecorder
        self.authority = authority
        self.host = host
        self.toolAdvertisementInvalidator = toolAdvertisementInvalidator
        self.now = now
        self.monotonicNow = monotonicNow
        turnBudget.bind(bridge: self)
        publishLinkPresentation()
        continuityChangeObserver = AgentSessionLinkNotificationObserverToken(
            token: NotificationCenter.default.addObserver(
                forName: .agentOverseerContinuityDidChange, object: nil, queue: nil
            ) { [weak self] _ in
                Task { [weak self] in await self?.refreshContinuityDiagnostics() }
            }
        )
    }

    /// Continuity notifications also observe a recovered initial read. Only the first ready snapshot
    /// seeds the ordinary launch coordinator; later save notifications repaint diagnostics only.
    private func refreshContinuityDiagnostics() async {
        guard let intentStore, !isFrozenForTermination else { return }
        if didFinishInitialIntentLoad, !didSeedLaunchEntries,
           let load = await intentStore.readyLaunchLoad
        {
            let mode = await intentStore.persistenceMode
            guard self.intentStore === intentStore, !isFrozenForTermination else { return }
            seedLaunchEntriesIfNeeded(load, mode: mode, recovered: true)
        }
        let state = await intentStore.saveState
        let detail = await intentStore.diagnostic
        if state == "saved" {
            persistencePresentation.availability = await intentStore.persistenceMode == .enabled ? .ready : .dormant
            persistencePresentation.dismissWarnings(ids: ["oversight.continuity.save"])
            if let detail {
                persistencePresentation.appendWarning(id: "oversight.continuity.recovery", message: detail)
            }
        } else if state == "pending" {
            persistencePresentation.availability = .saving
        } else if state == "not_persisted" {
            persistencePresentation.availability = .suppressed
        } else {
            persistencePresentation.availability = .blocked(detail ?? "Live links apply now; continuity saving is \(state), not durable or shared.")
        }
        publishPersistencePresentation()
    }

    // MARK: - Attachment

    func attach(host: AgentSessionLinkEndpointHost) {
        if self.host !== host {
            invalidateMenuCatalog()
        }
        self.host = host
        AgentSessionLinkInvalidationSink.invalidateBinding = { [weak self] windowID, tabID, reason in
            guard let self else { return }
            Task { @AgentSessionActor in
                await self.invalidateBinding(windowID: windowID, tabID: tabID, reason: reason)
            }
        }
        AgentSessionLinkInvalidationSink.overseerActivationRetired = { [weak self] sessionID in
            Task { @AgentSessionActor in
                guard let self, !self.isFrozenForTermination else { return }
                await self.invalidateToolAdvertisement(forObserverSession: sessionID)
            }
        }
        AgentSessionLinkInvalidationSink.messageTakenBack = { [weak self] itemID in
            Task { @AgentSessionActor in await self?.reportMessageTakenBack(itemID) }
        }
        AgentSessionLinkCandidateReadinessSignal.onChange = { [weak self] sessionID in
            self?.noteCandidateReadinessChanged(sessionID: sessionID)
        }
        AgentSessionLinkLocationInvalidationSink.refreshExactTargets = { [weak self] endpoints in
            self?.requestMonitorLocationRefresh(forExactTargetEndpoints: endpoints)
        }
        AgentSessionLinkLocationInvalidationSink.refreshObservedTargets = { [weak self] workspaceID in
            self?.requestMonitorLocationRefreshForObservedTargets(inWorkspace: workspaceID)
        }
        // Session removal cannot race unopened/restoring/blocked scope persistence. Before the
        // first attach the production registry is closed; this predicate follows the existing scope
        // runtime rather than duplicating its readiness state. Explicit ephemeral test bridges own
        // no saved authority and must not leave a dead weak predicate in the process-global fixture.
        // Suppressed production still has a requiresStore owner and remains fenced.
        if delegationScopes.persistenceMode == .requiresStore {
            AgentSessionDeletionRegistry.shared.installScopePersistenceAdmission(for: delegationScopes)
        }
        // Awaited by the registry rather than spawned: the deleting caller must not proceed to
        // metadata cleanup, the next batch file, or view-model teardown while this UUID's grants are
        // still live and its saved rows still on disk.
        AgentSessionDeletionRegistry.shared.commitObserver = { [weak self] sessionID, origin, fileRemoved in
            guard let self else { return }
            await handleCommittedSessionDeletion(sessionID, origin: origin, fileRemoved: fileRemoved)
            self.host?.agentSessionLinkForgetDeletedSubagent(sessionID)
        }
        AgentSessionDeletionRegistry.shared.changeObserver = { [weak self] in
            self?.noteCandidateReadinessChanged()
        }
        observeBindingChangesIfNeeded()
        observeCommunicationAvailability()
        startChangeFeedIfNeeded()
        // An attach can arrive *after* the store load, the restore gate, or a discovery level already
        // settled. Republishing the current level and marking reconciliation dirty is what keeps a
        // late window from losing all three; attach itself still restores nothing.
        host.agentSessionLinkPublishPersistencePresentation(persistencePresentation)
        publishLinkPresentation()
        noteTopologyMayHaveChanged()
        Task { [weak self] in
            await self?.requestProjectionRefresh()
        }
    }

    func observeCommunicationAvailability(_ tools: ToolAvailabilityStore? = nil) {
        guard communicationAvailability == nil else { return }
        let name = MCPWindowToolName.agentSessionLink
        let initialEnabled = tools?.isEnabledSnapshot(name) ?? !ToolAvailability.disabledToolsSnapshot().contains(name)
        let enabledLock = OSAllocatedUnfairLock(initialState: initialEnabled)
        communicationToolEnabled = { enabledLock.withLock { $0 } }
        let readiness = authority.communicationReadiness
        let bridgeRef = self
        Task { [weak bridgeRef] in
            let tokenID = await MainActor.run { [weak bridgeRef] () -> UUID in
                let resolvedTools = tools ?? .shared
                let isCurrentlyEnabled = resolvedTools.isEnabled(name)
                enabledLock.withLock { $0 = isCurrentlyEnabled }
                let sub = resolvedTools.$disabledTools.combineLatest(resolvedTools.$globallySuppressedTools)
                    .map { disabled, suppressed in disabled.contains(name) || suppressed.contains(name) }
                    .removeDuplicates().dropFirst()
                    .sink { [weak bridgeRef] disabled in
                        enabledLock.withLock { $0 = !disabled }
                        // @Published sends in willSet. Fence all live inventories synchronously behind
                        // the lock-backed readiness table, then reconcile authority asynchronously.
                        let preSampled = disabled ? readiness.sampleAllWithdrawn() : nil
                        Task { @AgentSessionActor [weak bridgeRef] in
                            bridgeRef?.noteCandidateReadinessChanged(
                                toolDisabled: disabled,
                                preSampledWithdrawal: preSampled
                            )
                        }
                    }
                return W25MainActorCancellables.retain(sub)
            }
            guard let bridgeRef, bridgeRef.communicationAvailability == nil else {
                W25MainActorCancellables.cancel(tokenID)
                return
            }
            bridgeRef.communicationAvailability = AnyCancellable {
                W25MainActorCancellables.cancel(tokenID)
            }
        }
    }

    /// Qualifies passive row preparation without inventing an endpoint or accepting duplicate claims.
    func canPrepareSidebarSession(_ descriptor: AgentSessionLinkComposeTabDescriptor) -> Bool {
        guard !isFrozenForTermination, let host else { return false }
        let claims = host.agentSessionLinkComposeTabDescriptors().filter { $0.sessionID == descriptor.sessionID }
        return claims == [descriptor]
    }

    /// Subscribes to the authoritative persistent-binding seam.
    ///
    /// `sessions.didSet` only sees a tab appearing or disappearing; it cannot see a tab that stays
    /// alive while its binding is replaced in place. `installPersistentSessionBinding` is the single
    /// mutation point for that, and it posts `.agentSessionBindingDidChange` for unbind, rebind, and
    /// delete alike. Observing it reads no window state and changes no focus.
    private func observeBindingChangesIfNeeded() {
        guard bindingChangeObserver == nil else { return }
        bindingChangeObserver = AgentSessionLinkNotificationObserverToken(
            token: NotificationCenter.default.addObserver(
                forName: .agentSessionBindingDidChange, object: nil, queue: nil
            ) { [weak self] note in
                guard let windowID = (note.userInfo?["routeID"] as? Int) ?? (note.userInfo?["windowID"] as? Int),
                      let tabID = note.userInfo?["tabID"] as? UUID
                else { return }
                Task { [weak self] in await self?.invalidateBinding(windowID: windowID, tabID: tabID) }
            }
        )
    }

    private func startChangeFeedIfNeeded() {
        guard changeFeedTask == nil else { return }
        changeFeedTask = Task { [weak self, authority] in
            let events = await authority.changeEvents()
            for await event in events {
                guard let self else { return }
                await applyChangeEvent(event)
            }
        }
    }

    func applyChangeEvent(_ event: DomainAgentSessionLinkChangeEvent) async {
        if event.communicationOnly {
            if event.kind != .targetStateChanged {
                await invalidateToolAdvertisement(for: event)
            }
            await refreshCommunicationProjection(for: event.affectedEndpoints, invalidateCatalog: false)
            return
        }
        // Activation retracts catalog readiness before active inventory can publish; revocation
        // publishes the reduced inventory before retracting the obsolete catalog observation.
        switch event.kind {
        case .activated:
            await invalidateToolAdvertisement(for: event)
            await requestProjectionRefresh(scope(for: event))
        case .revoked, .targetStateChanged, .draining, .shutdown:
            if event.kind == .targetStateChanged, let target = event.targetSessionID {
                // Preserve producer completion ordering before the ordinary event refresh.
                // The accepted snapshot and facts themselves already live atomically in authority.
                await chains[target]?.tail?.value
            }
            await requestProjectionRefresh(scope(for: event))
            await invalidateToolAdvertisement(for: event)
        }
    }

    /// Narrowest projection scope that can possibly have changed for one authority event.
    func scope(for event: DomainAgentSessionLinkChangeEvent) async -> ProjectionRefreshScope {
        if !event.affectedEndpoints.isEmpty {
            return .sessions(Set(event.affectedEndpoints.map(\.sessionID)))
        }
        switch event.kind {
        case .targetStateChanged:
            // Status-only: link membership did not change, so only the *observers* of this target can
            // render differently — their outbound rows carry its status. The target's own projection
            // lists inbound observers and is unaffected by its own status.
            guard let targetSessionID = event.targetSessionID else { return .full }
            let observers = await authority.links(forTarget: targetSessionID).items.map(\.observerSessionID)
            return .sessions(Set(observers))
        case .activated, .revoked:
            // Unlinked rows derive choices at opening. Only this pair needs authoritative writes;
            // catalog-key removals (including unrelated notice eviction) are reconciled by the pass.
            return .sessions(Set([event.observerSessionID, event.targetSessionID].compactMap(\.self)))
        case .draining, .shutdown:
            return .full
        }
    }

    /// Re-advertises `agent_session_link` for either endpoint whose any-link catalog state changed.
    ///
    /// Outbound membership still decides observer operations, while any exact inbound or outbound
    /// grant decides catalog visibility. Advertisement is never authority, so a lost or late
    /// notification only costs one stale `tools/list`; execution recomputes the exact live grant.
    func invalidateToolAdvertisement(for event: DomainAgentSessionLinkChangeEvent) async {
        var ids = Set(event.affectedEndpoints.map(\.sessionID))
        if event.kind == .activated || event.kind == .revoked {
            ids.formUnion([event.observerSessionID, event.targetSessionID].compactMap(\.self))
        }
        for id in ids {
            await toolAdvertisementInvalidator(id)
        }
    }

    /// Invalidates one observer's advertisement directly, without routing through the change feed.
    ///
    /// The feed is `bufferingNewest`, so a burst of authority events can drop the very event that
    /// would have refreshed `tools/list`. Every membership mutation already refreshes its projections
    /// inline; advertisement rides the same call so a dropped event cannot leave an observer
    /// permanently advertising the wrong tool set. Both paths are idempotent — the duplicate
    /// notification a delivered event produces is one redundant `tools/list`, whereas a lost one is
    /// stale until the next unrelated membership change.
    func invalidateToolAdvertisement(forObserverSession sessionID: UUID) async {
        await toolAdvertisementInvalidator(sessionID)
    }

    #if DEBUG
        /// Test seam: drains any queued projection refresh so assertions observe settled state.
        func test_settleProjections() async {
            await requestProjectionRefresh()
        }

        func test_settleTargetPublications() async {
            for chain in Array(chains.values) {
                await chain.tail?.value
            }
            // Tests that inspect projected rows or passive notices join the downstream work
            // explicitly. Agent reads join the target publication alone.
            await refreshTask?.value
        }

        func test_refreshStatus(sessionIDs: Set<UUID>) async {
            await requestProjectionRefresh(.sessions(sessionIDs))
        }

        func test_reinstallObservation(for candidate: AgentSessionLinkEndpointCandidate) {
            installObservation(for: candidate, initialActivity: nil)
        }

        func test_sourcePublicationSequence(for sessionID: UUID) -> UInt64? {
            nextSourcePublicationSequenceBySession[sessionID]
        }

        /// Test seam: starts the authority change feed alone.
        ///
        /// `attach(host:)` also installs the process-wide invalidation sink and a Combine binding
        /// subscription, neither of which a focused bridge test wants. Starting just the feed lets a
        /// test exercise the real event dispatch path — scope selection and tool-advertisement
        /// invalidation — instead of reimplementing that routing in the test.
        func test_startChangeFeed() {
            startChangeFeedIfNeeded()
        }
    #endif

    // MARK: - Durable intent store

    private(set) var activityRecorder: AgentSessionLinkActivityRecorder?

    func installActivityRecorder(_ recorder: AgentSessionLinkActivityRecorder) {
        activityRecorder = recorder
    }

    func recordAcceptedWake(_ claim: AgentSessionLinkOutboundPromptClaim, at acceptedAt: Date) {
        guard let activityRecorder, let passive = claim.passive else { return }
        let links = passive.receipt.deliveredStatuses.map {
            AgentSessionLinkActivityRecorder.Link(
                id: $0.reference.linkID, generation: $0.reference.generation,
                observer: claim.observerSessionID, target: $0.targetEndpoint.sessionID
            )
        } + passive.deliveredAttentionLinks.map {
            AgentSessionLinkActivityRecorder.Link(
                id: $0.reference.linkID, generation: $0.reference.generation,
                observer: claim.observerSessionID, target: $0.targetSessionID
            )
        }
        activityRecorder.record(.wake, links: links + passive.deliveredOverseerMessageLinks.map {
            AgentSessionLinkActivityRecorder.Link(
                id: $0.reference.linkID, generation: $0.reference.generation,
                observer: claim.observerSessionID, target: $0.targetSessionID
            )
        }, at: acceptedAt)
    }

    func recordInstruction(_ lease: DomainAgentSessionLinkLease, at acceptedAt: Date) {
        activityRecorder?.record(.instruction, links: [lease.activityLink], at: acceptedAt)
    }

    /// Installs (or clears) the durable intent store this process uses.
    ///
    /// Idempotent and explicit. Called by app composition once the launch policy is known.
    func installIntentStore(_ store: AgentSessionOversightIntentStore?) {
        intentStore = store
        guard store == nil else { return }
        persistencePresentation = .noDurableLayer
        publishPersistencePresentation()
    }

    /// Bootstraps durable oversight for this launch: install the store, perform the one launch read,
    /// publish the resulting level, and seed the bounded automatic worklist.
    ///
    /// Deliberately independent of window-session restore. The manifest is loaded even when
    /// auto-restore is off — dormant intent must survive, not be silently discarded because the user
    /// turned window restoration off for one launch.
    /// Restore consent continuity before any derived intent can attempt establishment.
    func bootstrapContinuity(scopeStore: DelegationScopeStore, intentStore: AgentSessionOversightIntentStore) async {
        await delegationScopes.bootstrap(store: scopeStore)
        await bootstrapIntentStore(intentStore)
    }

    func bootstrapIntentStore(_ store: AgentSessionOversightIntentStore) async {
        guard !isFrozenForTermination else { return }
        #if DEBUG
            test_beforeIntentBootstrap?()
        #endif
        _ = await ensureScopedLinkConsent()
        guard !isFrozenForTermination else { return }
        intentStore = store
        let mode = await store.persistenceMode
        turnBudget.configurePersistence(mode: mode)
        // Rechecked after every hop. A bootstrap suspended on the store actor can resume *after* the
        // freeze, and resuming would otherwise install a fresh, unfrozen coordinator and seed it with
        // a launch worklist during shutdown.
        guard !isFrozenForTermination else { return }
        let result = await store.loadForLaunch()
        guard intentStore === store, !isFrozenForTermination else { return }
        didFinishInitialIntentLoad = true
        let outcome = switch result {
        case .suppressed: 0
        case .blocked: 1
        case .ready: 2
        }
        var loadFields = ["recovered": 0, "outcome": outcome]
        if case let .ready(load) = result {
            loadFields["entries"] = load.allLinkTokens.count
            loadFields["repository_rows"] = load.repositoryRowCount
            loadFields["invalid_rows"] = load.invalidRowCount
        }
        restorePerfRecorder.startupPhase(.oversightIntentLoad, fields: loadFields)
        restorePerfRecorder.startupPhase(.oversightRestoreAdmission, fields: [
            "persistence_enabled": mode.allowsAutomaticRestore ? 1 : 0,
            "performs_io": mode.performsProductionFileIO ? 1 : 0,
            "outer_admitted": host?.agentSessionLinkRestoreTopologyState().admitsAutomaticRestore == true ? 1 : 0
        ])
        switch result {
        case .suppressed:
            persistencePresentation.availability = .suppressed
        case let .blocked(reason):
            persistencePresentation.availability = .blocked(
                AgentSessionOversightPersistenceCopy.message(for: reason)
            )
        case let .ready(load):
            persistencePresentation.availability = mode.allowsAutomaticRestore ? .ready : .dormant
            if load.source == .quarantined {
                persistencePresentation.appendWarning(
                    id: AgentSessionOversightWarningID.quarantined,
                    message: AgentSessionOversightPersistenceCopy.quarantined
                )
            }
            seedLaunchEntriesIfNeeded(load, mode: mode, recovered: false)
        }
        publishPersistencePresentation()
        noteTopologyMayHaveChanged()
    }

    private func seedLaunchEntriesIfNeeded(
        _ load: AgentSessionOversightIntentReadyLoad,
        mode: AgentSessionOversightPersistenceMode,
        recovered: Bool
    ) {
        guard !didSeedLaunchEntries, !isFrozenForTermination else { return }
        didSeedLaunchEntries = true
        if recovered {
            restorePerfRecorder.startupPhase(.oversightIntentLoad, fields: ["recovered": 1, "outcome": 2, "entries": load.allLinkTokens.count, "repository_rows": load.repositoryRowCount, "invalid_rows": load.invalidRowCount])
        }
        let topology = host?.agentSessionLinkRestoreTopologyState()
        restorePerfRecorder.startupPhase(.oversightRestoreAdmission, fields: [
            "persistence_enabled": mode.allowsAutomaticRestore ? 1 : 0,
            "performs_io": mode.performsProductionFileIO ? 1 : 0,
            "outer_admitted": topology?.admitsAutomaticRestore == true ? 1 : 0
        ])
        launchCoordinatorIfNeeded().loadLaunchEntries(load, automaticRestoreEnabled: mode.allowsAutomaticRestore)
        noteTopologyMayHaveChanged()
    }

    func launchCoordinatorIfNeeded() -> AgentSessionOversightLaunchCoordinator {
        if let launchCoordinator {
            return launchCoordinator
        }
        let coordinator = AgentSessionOversightLaunchCoordinator(
            delegate: self,
            deletionStatus: { AgentSessionDeletionRegistry.shared.deletionStatus(forSessionID: $0) },
            restorePerfRecorder: restorePerfRecorder,
            parkedReferences: parkedReferences
        )
        // Born frozen when the process already is. The freeze is a one-way latch on the bridge, so a
        // coordinator created afterwards has to inherit it rather than start a reconciliation drain
        // that quitting has no way to stop.
        if isFrozenForTermination {
            coordinator.freeze()
        }
        launchCoordinator = coordinator
        return coordinator
    }
}
