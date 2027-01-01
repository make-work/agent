import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

/// Thread-safe mirror of currently parked close-captured references owned by
/// `AgentSessionOversightLaunchCoordinator`, allowing any-actor readers (such as
/// `OperatorPresenceCoordinator`) to check parked status synchronously without stale caches.
package final class AgentSessionOversightParkedReferenceIndex: Sendable {
    package struct Key: Hashable {
        package let pair: AgentSessionOversightIntent
        package let token: AgentSessionOversightIntentToken
        package let assertionGeneration: UInt64

        package init(
            pair: AgentSessionOversightIntent,
            token: AgentSessionOversightIntentToken,
            assertionGeneration: UInt64
        ) {
            self.pair = pair
            self.token = token
            self.assertionGeneration = assertionGeneration
        }
    }

    private let parkedByKey = OSAllocatedUnfairLock<[Key: DomainAgentSessionLinkReference]>(initialState: [:])

    package init() {}

    package func replace(_ entries: [Key: DomainAgentSessionLinkReference]) {
        parkedByKey.withLock { $0 = entries }
    }

    package func update(
        removing oldKey: Key?,
        setting newEntry: (key: Key, reference: DomainAgentSessionLinkReference)?
    ) {
        guard oldKey != nil || newEntry != nil else { return }
        parkedByKey.withLock { parked in
            if let oldKey, oldKey != newEntry?.key {
                parked.removeValue(forKey: oldKey)
            }
            if let newEntry {
                parked[newEntry.key] = newEntry.reference
            }
        }
    }

    package func contains(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64,
        reference: DomainAgentSessionLinkReference
    ) -> Bool {
        parkedByKey.withLock {
            $0[Key(pair: pair, token: token, assertionGeneration: generation)] == reference
        }
    }
}

// Restores durable oversight intents into live links after launch and window restore.
//
// Owns the restore topology state, the terminal reasons a restore can end with, and the coordinator
// that waits on `AgentSessionLinkEndpointResolver` readiness for both endpoints before asking
// `AgentSessionLinkRuntimeBridge` to recreate each link; `AgentSessionOversightIntentStore` is its
// source and `AgentSessionDeletionRegistry` tells it which sessions are gone for good. Invariants:
// an intent is replayed against exact restoration-ready incarnations only, never against a UUID
// match alone; restore never starts a run, publishes prompt inventory, or arms an Auto-wake by
// itself — the bootstrap after restore goes through the ordinary publication path. The only
// hydration it causes is a passive transcript load of the background tabs a saved pair
// is actually waiting on, so saved oversight comes back at launch instead of only after the user
// happens to open every endpoint's tab.

// MARK: - Delegate

/// The narrow slice of the bridge the coordinator drives.
///
/// A protocol rather than closures so the whole pass algorithm can be exercised without an authority,
/// a store, or a window — and so the coordinator can never reach past these five operations into
/// authority state it has no business touching.
@AgentSessionActor
package protocol AgentSessionOversightLaunchCoordinatorDelegate: AnyObject {
    var launchCoordinatorHost: (any AgentSessionOversightLaunchHost)? { get }
    /// Termination freeze. A frozen process makes no new missing classification and performs no
    /// cleanup, so grace-uncertain and lazy entries stay durable for the next launch.
    var launchCoordinatorIsFrozen: Bool { get }

    /// Typed links require two eligible peers. A transient refusal here must not spend
    /// the bounded establishment budget for this unchanged hydration proof.
    func launchCoordinatorCommunicationReady(_ proof: AgentSessionOversightRestorationProof) -> Bool
    func launchCoordinatorTargetFailure(for candidate: AgentSessionLinkEndpointCandidate, observerSessionID: UUID) -> AgentSessionLinkResolveFailure?

    /// The one shared fresh-establishment path. Restoration never reconstructs a grant itself.
    ///
    /// - Parameter proof: the binding-qualified hydration proof this entry was classified against.
    ///   It travels *through* the shared path rather than being re-derived inside it, because the
    ///   endpoint eligibility alone does not preserve the exact hydration outcome across awaits.
    func launchCoordinatorEstablish(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?,
        proof: AgentSessionOversightRestorationProof?
    ) async -> AgentSessionLinkEstablishmentResult

    /// Expected-token removal, taken in the pair's retirement lane.
    ///
    /// A stale token can never delete an intent a newer re-add reasserted, and the lane additionally
    /// stops a cleanup already suspended on the store actor from committing after an explicit Add
    /// reused the exact token it holds.
    func launchCoordinatorRemoveIntent(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64?
    ) async -> AgentSessionOversightIntentMutationReceipt

    /// Revokes one exact restored grant generation. Used only by the active-entry audit, which never
    /// requeues the entry afterwards.
    func launchCoordinatorRevoke(reference: DomainAgentSessionLinkReference) async

    /// Reports an aggregate, identifier-free warning for the persistence surface.
    func launchCoordinatorReportWarning(id: String, message: String)
    /// Removes a transient aggregate notice after its condition no longer holds.
    func launchCoordinatorClearWarning(id: String)

    /// Asks the host to passively load the persisted state of these described-but-unhydrated
    /// sessions, so a waiting launch entry can reach restoration readiness without the user opening
    /// each tab. Fire-and-forget: readiness changes re-enter the pass through the ordinary signal.
    func launchCoordinatorRequestHydration(sessionIDs: Set<UUID>)

    /// Resolves only saved targets named by waiting intents before missing classification. Returned
    /// identities have uncertain saved state and must not be retired as missing in this pass.
    func launchCoordinatorPrepareSavedTargets(_ pairs: [AgentSessionOversightIntent]) async -> Set<UUID>
    func launchCoordinatorDemandDormantObserver(_ pair: AgentSessionOversightIntent, generation: UUID) async -> Bool
    /// Releases temporary runtime ownership after every establishment/early-exit path in the pass.
    func launchCoordinatorFinishSavedTargetPreparation()
}

package extension AgentSessionOversightLaunchCoordinatorDelegate {
    func launchCoordinatorCommunicationReady(_: AgentSessionOversightRestorationProof) -> Bool {
        false
    }

    func launchCoordinatorTargetFailure(for candidate: AgentSessionLinkEndpointCandidate, observerSessionID: UUID) -> AgentSessionLinkResolveFailure? {
        AgentSessionLinkEndpointEligibility.targetResolveFailure(for: candidate, observerSessionID: observerSessionID)
    }

    func launchCoordinatorDemandDormantObserver(_: AgentSessionOversightIntent, generation _: UUID) async -> Bool {
        false
    }

    func launchCoordinatorFinishSavedTargetPreparation() {}

    func launchCoordinatorPrepareSavedTargets(_ pairs: [AgentSessionOversightIntent]) async -> Set<UUID> {
        []
    }
}

// MARK: - Coordinator

/// Reauthorizes launch-loaded and exact close-captured oversight intent after every barrier.
///
/// Three properties define it:
///
/// - It is *bounded*: launch-loaded pairs and reference-backed pairs captured at window close enter
///   the worklist. Other interactive pairs remain owned by the ordinary interactive path.
/// - It is *reason-aware*: it distinguishes "the window topology we expected was fully observed" from
///   "we gave up waiting", and only the former lets an absent session be classified as gone.
/// - It is *not a controller*: one MainActor task drains events, without timers or polling.
///   Described background endpoints receive bounded passive hydration requests.
///
/// Each automatic entry may reserve once, with one fresh allowance per exact captured window close.
/// Other lifecycle revocation ends the entry permanently; no-reference waiting pairs are not rearmed.
@AgentSessionActor
package final class AgentSessionOversightLaunchCoordinator {
    private var restorePerfRecorder: any WorkspaceRestorePerfRecording

    package func installRestorePerfRecorder(_ recorder: any WorkspaceRestorePerfRecording) {
        restorePerfRecorder = recorder
    }

    // MARK: Entry state

    package enum EntryState: Equatable {
        /// Waiting on topology, discovery, lazy binding hydration, or readiness.
        case waiting
        /// Inside the shared establishment path.
        case establishing
        /// A live restored grant.
        case active
        /// Terminal, and its durable removal could not be written. Retried only on the permitted
        /// triggers, never by an ordinary topology event.
        case cleanupPending(AgentSessionOversightIntentToken)
        case terminal(AgentSessionOversightLaunchTerminalReason)
    }

    private struct ObservedPlacement: Hashable {
        let windowID: Int
        let workspaceID: UUID
    }

    private struct Entry {
        let pair: AgentSessionOversightIntent
        var token: AgentSessionOversightIntentToken?
        var state: EntryState = .waiting
        /// Presentation-only result of the latest topology census, never establishment authority.
        var isBlockedByDuplicate = false
        /// Once true, no automatic retry is allowed unless exact window-close ownership rearms it or a
        /// refused establishment spends one of its bounded per-launch retries.
        var didStartReservation = false
        /// Refused establishments against `lastRefusedProof`. Bounds automatic retries of one exact
        /// endpoint pair state; never a deletion trigger.
        var refusedEstablishmentCount = 0
        /// The proof the last refusal was classified against. A different proof (a new incarnation or
        /// readiness) is new evidence and earns a fresh retry budget.
        var lastRefusedProof: AgentSessionOversightRestorationProof?
        var demandedGeneration: UUID?
        /// Sessions this launch has actually seen described or live at least once.
        ///
        /// Under a topology that proves absence, this distinguishes a session that was here and went
        /// away (`.bindingDrift`) from one that never appeared (`.missing`). Under an uncertain
        /// topology it proves nothing: the pair keeps waiting, without a grant, for its window.
        var observedSessions: Set<UUID> = []
        /// Last-observed physical compose-tab placements per waiting endpoint session ID.
        var observedPlacementsBySessionID: [UUID: Set<ObservedPlacement>] = [:]
        /// A retained execution candidate cannot clear a pause. The saved tab must be visible again.
        var workspaceSwitchPausedWorkspacesBySessionID: [UUID: UUID] = [:]
        /// The exact incarnations and grant generation this entry was activated against.
        ///
        /// Without them an active entry could never be re-audited: a late duplicate, a target that
        /// became a child or started closing, a permanent observer-policy loss, and observed binding
        /// drift are all invisible to a check that only knows the session UUIDs.
        var observerEndpoint: DomainAgentSessionLinkEndpointIdentity?
        var targetEndpoint: DomainAgentSessionLinkEndpointIdentity?
        var reference: DomainAgentSessionLinkReference?
        /// The pair's assertion generation this entry belongs to.
        ///
        /// Launch-loaded rows start at zero: they were restored, not asserted by anyone in this
        /// process. An explicit Add bumps it, which is what makes a retirement decided before that
        /// Add compare out instead of deleting what the user just recreated.
        var assertionGeneration: UInt64 = 0
        /// Non-nil rearms restoration; only this capture may authorize a pre-close Unlink.
        var parkedReference: DomainAgentSessionLinkReference?
        /// Retained after relink to fence delayed cleanup of a predecessor under the same token.
        var closedReferences: Set<DomainAgentSessionLinkReference> = []
        #if DEBUG
            /// A waiting entry is re-evaluated on every event, so its "still waiting" diagnostic is
            /// reported once per entry rather than once per pass.
            var didLogWaiting = false
        #endif
    }

    @AgentSessionActor
    private final class EntryTable {
        private var storage: [AgentSessionOversightIntent: Entry] = [:]
        private var activeParkedByPair: [AgentSessionOversightIntent: (key: AgentSessionOversightParkedReferenceIndex.Key, reference: DomainAgentSessionLinkReference)] = [:]
        private let parkedReferences: AgentSessionOversightParkedReferenceIndex

        init(parkedReferences: AgentSessionOversightParkedReferenceIndex) {
            self.parkedReferences = parkedReferences
            parkedReferences.replace([:])
        }

        var values: Dictionary<AgentSessionOversightIntent, Entry>.Values {
            storage.values
        }

        subscript(_ pair: AgentSessionOversightIntent) -> Entry? {
            get { storage[pair] }
            set {
                storage[pair] = newValue
                syncParkedReference(for: pair, entry: newValue)
            }
        }

        private func syncParkedReference(for pair: AgentSessionOversightIntent, entry: Entry?) {
            let next: (key: AgentSessionOversightParkedReferenceIndex.Key, reference: DomainAgentSessionLinkReference)? = if let entry,
                                                                                                                             let parked = entry.parkedReference,
                                                                                                                             entry.closedReferences.contains(parked),
                                                                                                                             let token = entry.token
            {
                (
                    key: .init(pair: pair, token: token, assertionGeneration: entry.assertionGeneration),
                    reference: parked
                )
            } else {
                nil
            }
            let previous = activeParkedByPair[pair]
            if previous?.key == next?.key, previous?.reference == next?.reference {
                return
            }
            if let next {
                activeParkedByPair[pair] = next
            } else {
                activeParkedByPair.removeValue(forKey: pair)
            }
            parkedReferences.update(removing: previous?.key, setting: next)
        }
    }

    // MARK: State

    private weak var delegate: (any AgentSessionOversightLaunchCoordinatorDelegate)?
    private let deletionStatus: @AgentSessionActor (UUID) -> AgentSessionDeletionStatus
    package let parkedReferences: AgentSessionOversightParkedReferenceIndex
    /// Stable, serial pair order; extended only by exact close capture.
    private var launchPairOrder: [AgentSessionOversightIntent] = []
    private let entries: EntryTable

    private var topology: AgentSessionOversightRestoreTopologyState = .pending
    private var storeIsReady = false
    private var isFrozen = false
    private var didLoadLaunchEntries = false
    private var reportedTerminalSummaryIDs: Set<String> = []
    /// Tracks the condition edge, not warning presence, so Dismiss survives ordinary passes.
    private var wasDuplicateBlocked = false

    private var isDirty = false
    private var drainTask: Task<Void, Never>?
    private var observerDemand: Task<Void, Never>?

    package init(
        delegate: (any AgentSessionOversightLaunchCoordinatorDelegate)? = nil,
        deletionStatus: @escaping @AgentSessionActor (UUID) -> AgentSessionDeletionStatus,
        restorePerfRecorder: any WorkspaceRestorePerfRecording = NoopWorkspaceRestorePerfRecorder(),
        parkedReferences: AgentSessionOversightParkedReferenceIndex = .init()
    ) {
        self.delegate = delegate
        self.deletionStatus = deletionStatus
        self.restorePerfRecorder = restorePerfRecorder
        self.parkedReferences = parkedReferences
        entries = EntryTable(parkedReferences: parkedReferences)
    }

    package func attach(delegate: any AgentSessionOversightLaunchCoordinatorDelegate) {
        self.delegate = delegate
    }

    // MARK: Inputs

    /// Installs the fixed launch worklist from the one and only ready load.
    ///
    /// Idempotent: a second load (a repeated bootstrap, an attach after the first) must not resurrect
    /// entries this launch already terminalized.
    package func loadLaunchEntries(
        _ load: AgentSessionOversightIntentReadyLoad,
        automaticRestoreEnabled: Bool
    ) {
        let previousCount = launchPairOrder.count
        defer {
            restorePerfRecorder.startupPhase(.oversightLaunchSeed, fields: [
                "entries": load.allLinkTokens.count,
                "appended": launchPairOrder.count - previousCount,
                "launch_entries": launchPairOrder.count,
                "automatic_restore_enabled": automaticRestoreEnabled ? 1 : 0,
                "did_load_entries": didLoadLaunchEntries ? 1 : 0
            ])
        }
        storeIsReady = true
        guard automaticRestoreEnabled, !didLoadLaunchEntries else {
            markDirty()
            return
        }
        didLoadLaunchEntries = true
        let ordered = load.allLinkTokens.keys.sorted(by: AgentSessionOversightIntent.canonicallyOrdered)
        for pair in ordered where entries[pair] == nil {
            launchPairOrder.append(pair)
            entries[pair] = Entry(pair: pair, token: load.allLinkTokens[pair])
        }
        markDirty()
    }

    package func updateTopologyState(_ state: AgentSessionOversightRestoreTopologyState) {
        guard topology != state else { return }
        topology = state
        restorePerfRecorder.startupPhase(.oversightRestoreAdmission, fields: [
            "outer_admitted": state.admitsAutomaticRestore ? 1 : 0,
            "topology_changed": 1
        ])
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.topology",
                fields: [
                    "state": state.diagnosticLabel,
                    "abandonedEntries": String(state.abandonedEntryCount),
                    "launchPairs": String(launchPairOrder.count)
                ]
            )
        #endif
        markDirty()
    }

    package var currentTopologyState: AgentSessionOversightRestoreTopologyState {
        topology
    }

    /// The one reconciliation trigger. Every event funnels here; none of them carries authority.
    package func markDirty() {
        guard !isFrozen else { return }
        isDirty = true
        guard drainTask == nil else { return }
        drainTask = Task { @AgentSessionActor [weak self] in
            var work = DiscoveryWork()
            while let self, isDirty, !isFrozen {
                isDirty = false
                await performPass(work: &work)
                if !isDirty || isFrozen {
                    work.owner?.launchCoordinatorFinishSavedTargetPreparation()
                    work.owner = nil
                }
            }
            self?.drainTask = nil
        }
    }

    /// Waits for the currently queued reconciliation to settle. Test and shutdown seam only.
    package func settle() async {
        while let task = drainTask ?? observerDemand {
            await task.value
            if drainTask == task { break }
        }
    }

    // MARK: Interactive and lifecycle notifications

    /// A user Add or Stop changed this pair's durable token.
    ///
    /// A launch entry whose pair the user just acted on is handed to the interactive path, and its
    /// at-most-once budget no longer constrains that explicit work.
    ///
    /// Crucially this also *retires any pending cleanup* for the pair. A user who explicitly re-adds
    /// a pair whose automatic cleanup failed has reasserted it; leaving the failed cleanup queued
    /// would let **Retry saving** later delete the intent they just recreated.
    package func noteInteractiveTokenChange(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?
    ) {
        guard var entry = entries[pair] else { return }
        entry.token = token
        entry.parkedReference = nil
        entry.closedReferences.removeAll()
        entry.workspaceSwitchPausedWorkspacesBySessionID.removeAll()
        if let generation { entry.assertionGeneration = generation }
        entry.state = token == nil ? .terminal(.lifecycleRevoked) : .active
        // The interactive path owns this pair from here, so the automatic entry stops carrying an
        // incarnation to audit: a user Add is explicit work, not a launch entry whose grant this
        // coordinator may later revoke on its own initiative.
        entry.observerEndpoint = nil
        entry.targetEndpoint = nil
        entry.reference = nil
        entries[pair] = entry
        synchronizeDuplicateWarning()
        markDirty()
    }

    /// Runtime authority revoked a restored grant. Never requeued.
    ///
    /// Durable removal is the bridge's job — it captured `(reference, pair, token)` before the
    /// authority call and can compare-remove exactly its own token. This only records that the entry
    /// is finished for the rest of the launch.
    package func noteRevocation(
        pair: AgentSessionOversightIntent,
        assertedAt generation: UInt64?,
        preservesIntent: Bool
    ) {
        guard var entry = entries[pair] else { return }
        guard !preservesIntent else { return }
        // A lifecycle owner captures this before its authority hop. An explicit Add can reassert the
        // same durable token while that hop is suspended, so token equality alone cannot authorize
        // terminalizing the newer interactive entry.
        guard generation.map({ $0 == entry.assertionGeneration }) ?? true else { return }
        entry.token = nil
        entry.reference = nil
        entry.parkedReference = nil
        entry.closedReferences.removeAll()
        // An audit that already recorded *why* this entry ended keeps its reason: the revocation it
        // triggered is the consequence, not the diagnosis.
        if case .terminal = entry.state {} else {
            entry.state = .terminal(.lifecycleRevoked)
        }
        entries[pair] = entry
        synchronizeDuplicateWarning()
    }

    /// Capture exact saved ownership synchronously, before close hides either endpoint.
    package func noteWindowClose(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64,
        reference: DomainAgentSessionLinkReference
    ) {
        guard !isFrozen else { return }
        var entry = entries[pair] ?? Entry(pair: pair, token: token)
        guard entry.token == token, entry.assertionGeneration <= generation else { return }
        if case .cleanupPending = entry.state { return }
        if entry.assertionGeneration != generation {
            entry.closedReferences.removeAll()
        }
        // Historical cleanup ownership cannot replace the successor's current parked owner.
        if entry.closedReferences.contains(reference), entry.parkedReference != reference { return }
        entry.assertionGeneration = generation
        entry.parkedReference = reference
        entry.closedReferences.insert(reference)
        entry.state = .terminal(.lifecycleRevoked)
        entry.reference = nil
        entry.observerEndpoint = nil
        entry.targetEndpoint = nil
        entries[pair] = entry
        if !launchPairOrder.contains(pair) { launchPairOrder.append(pair) }
        markDirty()
    }

    /// Rebinds an already-parked close entry to a replacement durable token minted by post-store
    /// compensation without clearing parking, so same-process window reopen still restores it.
    /// Never invents a parked reference or creates an entry for dormant/uncaptured slots.
    package func rebindParkedToken(
        pair: AgentSessionOversightIntent,
        ifParkedReference expectedReference: DomainAgentSessionLinkReference,
        previousToken: AgentSessionOversightIntentToken,
        previousAssertionGeneration: UInt64,
        to token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64
    ) {
        guard !isFrozen,
              var entry = entries[pair],
              entry.parkedReference == expectedReference,
              entry.closedReferences.contains(expectedReference),
              entry.token == previousToken,
              entry.assertionGeneration == previousAssertionGeneration
        else { return }
        entry.token = token
        entry.assertionGeneration = generation
        entry.state = .terminal(.lifecycleRevoked)
        entry.observerEndpoint = nil
        entry.targetEndpoint = nil
        entry.reference = nil
        entries[pair] = entry
        synchronizeDuplicateWarning()
        markDirty()
    }

    /// Updates the durable token of an existing unparked launch entry after post-store compensation
    /// without inventing parking or promoting a terminal/dormant slot back to active/waiting.
    package func updateUnparkedTokenPreservingState(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64
    ) {
        guard !isFrozen,
              var entry = entries[pair],
              entry.parkedReference == nil
        else { return }
        entry.token = token
        entry.assertionGeneration = generation
        entries[pair] = entry
        synchronizeDuplicateWarning()
        markDirty()
    }

    /// Returns the exact captured parked reference for `pair` ONLY if an entry already holds a
    /// genuine parked close capture matching `token` and `assertionGeneration`. Never creates or
    /// mutates state.
    package func parkedReference(
        for pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64
    ) -> DomainAgentSessionLinkReference? {
        guard let entry = entries[pair],
              let parked = entry.parkedReference,
              entry.closedReferences.contains(parked),
              entry.token == token,
              entry.assertionGeneration == generation
        else { return nil }
        return parked
    }

    /// Transfers active-entry audit ownership to a rollback reference restored after a rejected
    /// interactive replacement, fenced by exact token, assertion generation, and prior reference.
    /// Returns `true` ONLY when exact ownership transferred; callers must revoke the replacement
    /// on `false` so no live restored grant escapes active audit.
    @discardableResult
    package func rebindActiveRestoredReference(
        pair: AgentSessionOversightIntent,
        from previousReference: DomainAgentSessionLinkReference,
        to replacementReference: DomainAgentSessionLinkReference,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard !isFrozen,
              var entry = entries[pair],
              entry.state == .active,
              entry.reference == previousReference,
              entry.token == token,
              entry.assertionGeneration == generation
        else { return false }
        entry.reference = replacementReference
        entry.observerEndpoint = observerEndpoint
        entry.targetEndpoint = targetEndpoint
        entries[pair] = entry
        markDirty()
        return true
    }

    /// Requeues an exact `.active` launch entry after transient rollback failure (for example,
    /// incomplete discovery at rollback time) without reviving already-terminal entries. Retains
    /// both original exact endpoint identities so active duplicate and exact-binding checks are
    /// enforced before any retry can establish.
    @discardableResult
    package func requeueActiveRestoredAfterTransientRollbackFailure(
        pair: AgentSessionOversightIntent,
        reference previousReference: DomainAgentSessionLinkReference,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64
    ) -> Bool {
        guard !isFrozen,
              var entry = entries[pair],
              entry.state == .active,
              entry.reference == previousReference,
              entry.token == token,
              entry.assertionGeneration == generation,
              entry.observerEndpoint != nil,
              entry.targetEndpoint != nil
        else { return false }
        entry.state = .waiting
        entry.didStartReservation = false
        entry.reference = nil
        entries[pair] = entry
        markDirty()
        return true
    }

    /// Marks waiting launch entries whose observed endpoint lived on `(windowID, leavingWorkspaceID)`
    /// so an offscreen execution candidate cannot restore the link until its saved tab returns.
    package func noteWorkspaceSwitch(windowID: Int, leavingWorkspaceID workspaceID: UUID) {
        guard !isFrozen else { return }
        let placement = ObservedPlacement(windowID: windowID, workspaceID: workspaceID)
        for pair in launchPairOrder {
            guard var entry = entries[pair], entry.state == .waiting || entry.state == .establishing else { continue }
            let departingSessionIDs = [pair.observerSessionID, pair.targetSessionID].filter { sessionID in
                entry.observedPlacementsBySessionID[sessionID]?.contains(placement) == true
                    && entry.workspaceSwitchPausedWorkspacesBySessionID[sessionID] != workspaceID
            }
            guard !departingSessionIDs.isEmpty else { continue }
            for sessionID in departingSessionIDs {
                entry.workspaceSwitchPausedWorkspacesBySessionID[sessionID] = workspaceID
            }
            entries[pair] = entry
        }
    }

    package func isPausedForWorkspaceSwitch(pair: AgentSessionOversightIntent) -> Bool {
        entries[pair]?.workspaceSwitchPausedWorkspacesBySessionID.isEmpty == false
    }

    package func permitsCloseRetirement(
        _ reference: DomainAgentSessionLinkReference,
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?
    ) -> Bool {
        entries[pair]?.parkedReference == reference
            && preservesClosedReference(reference, pair: pair, token: token, assertedAt: generation)
    }

    package func preservesClosedReference(
        _ reference: DomainAgentSessionLinkReference,
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken?,
        assertedAt generation: UInt64?
    ) -> Bool {
        guard let entry = entries[pair] else { return false }
        return entry.token == token && entry.assertionGeneration == generation
            && entry.closedReferences.contains(reference)
    }

    package func permitsRemoval(pair: AgentSessionOversightIntent, token: AgentSessionOversightIntentToken) -> Bool {
        guard let entry = entries[pair], entry.token == token, entry.parkedReference == nil else { return false }
        switch entry.state {
        case .terminal, .cleanupPending: return true
        default: return false
        }
    }

    /// A window, tab, workspace, or binding teardown covering these sessions.
    ///
    /// Deliberately only a wake-up. A waiting entry holds no grant, so no authority notice ever
    /// mentions it and `settleDurableIntent` has nothing to remove — but only the reconciliation
    /// pass can read the resulting descriptor/candidate topology and tell an ordinary close apart
    /// from an in-place rebind, so the decision stays there.
    package func noteLifecycleEnded(sessionIDs: Set<UUID>) {
        guard !isFrozen, !sessionIDs.isEmpty else { return }
        guard launchPairOrder.contains(where: {
            sessionIDs.contains($0.observerSessionID) || sessionIDs.contains($0.targetSessionID)
        }) else {
            return
        }
        markDirty()
    }

    /// Records a cleanup whose durable removal could not be written.
    package func noteCleanupPending(
        pair: AgentSessionOversightIntent,
        token: AgentSessionOversightIntentToken,
        assertedAt generation: UInt64?
    ) {
        var entry = entries[pair] ?? Entry(pair: pair, token: token)
        guard generation.map({ $0 >= entry.assertionGeneration }) ?? true else { return }
        entry.token = token
        entry.parkedReference = nil
        entry.closedReferences.removeAll()
        if let generation { entry.assertionGeneration = generation }
        entry.state = .cleanupPending(token)
        entries[pair] = entry
        if !launchPairOrder.contains(pair) { launchPairOrder.append(pair) }
        synchronizeDuplicateWarning()
    }

    /// The token a still-owed cleanup for `pair` would remove, if any.
    package func pendingCleanupToken(for pair: AgentSessionOversightIntent) -> AgentSessionOversightIntentToken? {
        if case let .cleanupPending(token) = entries[pair]?.state { token } else { nil }
    }

    package var hasPendingCleanup: Bool {
        entries.values.contains { if case .cleanupPending = $0.state { true } else { false } }
    }

    /// One of the few permitted cleanup retry triggers. Ordinary topology events never reach here.
    ///
    /// - Parameter ignoringFreeze: `true` only for the single bounded retry the termination sequence
    ///   performs inside its total deadline. It admits no new work: every entry it walks already owed
    ///   this exact expected-token write before the freeze.
    package func retryPendingCleanup(ignoringFreeze: Bool = false) async {
        guard let delegate else { return }
        guard ignoringFreeze || (!isFrozen && !delegate.launchCoordinatorIsFrozen) else { return }
        #if DEBUG
            let attempted = pendingCleanupCount
        #endif
        for pair in launchPairOrder {
            guard case let .cleanupPending(token) = entries[pair]?.state,
                  let assertion = entries[pair]?.assertionGeneration
            else {
                continue
            }
            let receipt = await delegate.launchCoordinatorRemoveIntent(
                pair: pair,
                token: token,
                assertedAt: assertion
            )
            guard var entry = entries[pair],
                  case .cleanupPending = entry.state,
                  entry.assertionGeneration == assertion
            else {
                continue
            }
            switch receipt.outcome {
            case .applied, .unchanged, .absent:
                entry.state = .terminal(.lifecycleRevoked)
                entry.token = nil
                entry.parkedReference = nil
                entry.closedReferences.removeAll()
                entries[pair] = entry
            case .tokenMismatch:
                // A newer same-token assertion compared this retry out. Its interactive notification
                // normally replaced the entry already; if it has not arrived yet, leave this cleanup
                // pending rather than terminalizing the newer intent.
                guard receipt.assertionGeneration == assertion else { continue }
                entry.state = .terminal(.lifecycleRevoked)
                entry.token = nil
                entry.parkedReference = nil
                entry.closedReferences.removeAll()
                entries[pair] = entry
            case .writeFailed, .blocked:
                continue
            }
        }
        #if DEBUG
            let stillPending = pendingCleanupCount
            restorePerfRecorder.event(
                "oversight.cleanupRetry",
                fields: [
                    "attempted": String(attempted),
                    "cleared": String(attempted - stillPending),
                    "stillPending": String(stillPending)
                ]
            )
        #endif
    }

    /// Synchronous termination freeze: no new classification, no cleanup, no reservation.
    package func freeze() {
        isFrozen = true
        isDirty = false
        observerDemand?.cancel()
        observerDemand = nil
        drainTask?.cancel()
        drainTask = nil
        clearDuplicateFlags()
        synchronizeDuplicateWarning()
    }

    // MARK: Diagnostics

    private struct DiscoveryBarrierDiagnosticState: Equatable {
        let windows: Int
        let incompleteWindows: Int

        var completed: Bool {
            windows > 0 && incompleteWindows == 0
        }
    }

    private var lastLoggedDiscoveryBarrier: DiscoveryBarrierDiagnosticState?
    private var loggedUnresolvedPairs: Set<AgentSessionOversightIntent> = []

    private func logUnresolvedPairIfNeeded(_ pair: AgentSessionOversightIntent) {
        guard loggedUnresolvedPairs.insert(pair).inserted else { return }
        restorePerfRecorder.oversightRestoreAttempt(observer: pair.observerSessionID, target: pair.targetSessionID, outcome: .endpointUnresolved)
    }

    private var lastLoggedDiscoveryByWindow: [Int: AgentSessionLinkDiscoveryState] = [:]

    private func logDiscoveryBarrierChange(_ discovery: [AgentSessionLinkDiscoveryState]) {
        var current: [Int: AgentSessionLinkDiscoveryState] = [:]
        for level in discovery {
            let windowID = level.epoch.windowID
            current[windowID] = level
            if lastLoggedDiscoveryByWindow[windowID] != level {
                restorePerfRecorder.startupPhase(
                    .oversightDiscoveryBarrier, debug: true,
                    window: windowID,
                    fields: ["registered": 1, "epoch": Int(clamping: level.epoch.generation), "completed": level.isComplete ? 1 : 0]
                )
            }
        }
        for windowID in lastLoggedDiscoveryByWindow.keys.sorted() where current[windowID] == nil {
            restorePerfRecorder.startupPhase(.oversightDiscoveryBarrier, debug: true, window: windowID, fields: ["registered": 0])
        }
        lastLoggedDiscoveryByWindow = current
        let state = DiscoveryBarrierDiagnosticState(
            windows: discovery.count,
            incompleteWindows: discovery.count { !$0.isComplete }
        )
        guard state != lastLoggedDiscoveryBarrier else { return }
        lastLoggedDiscoveryBarrier = state
        restorePerfRecorder.startupPhase(
            .oversightDiscoveryBarrier,
            fields: [
                "windows": state.windows,
                "incomplete_windows": state.incompleteWindows,
                "completed": state.completed ? 1 : 0
            ]
        )
    }

    #if DEBUG
        /// Reported once per pending episode. Every candidate-readiness and topology event re-enters
        /// the pass, so an un-deduplicated "still waiting on discovery" line would drown the log.
        private var didLogDiscoveryPending = false

        private var pendingCleanupCount: Int {
            entries.values.count { if case .cleanupPending = $0.state { true } else { false } }
        }

        private func logDiscoveryPendingOnce(_ discovery: [AgentSessionLinkDiscoveryState]) {
            guard !launchPairOrder.isEmpty, !didLogDiscoveryPending else { return }
            didLogDiscoveryPending = true
            restorePerfRecorder.event(
                "oversight.discovery",
                fields: [
                    "state": "pending",
                    "windows": String(discovery.count),
                    "complete": String(discovery.count(where: \.isComplete))
                ]
            )
        }

        private func logWaitingOnce(pair: AgentSessionOversightIntent) {
            guard var entry = entries[pair], !entry.didLogWaiting else { return }
            entry.didLogWaiting = true
            entries[pair] = entry
            logReconcile(pair: pair, outcome: "waiting")
        }

        /// Endpoints are reported as truncated identifier prefixes, exactly as window restore reports
        /// workspaces. A full session UUID is an addressable oversight endpoint and is never logged;
        /// names, transcript content, and worktree paths never reach this surface at all.
        private func logReconcile(
            pair: AgentSessionOversightIntent,
            outcome: String,
            reason: String? = nil
        ) {
            var fields = [
                "outcome": outcome,
                "observer": restorePerfRecorder.shortID(pair.observerSessionID),
                "target": restorePerfRecorder.shortID(pair.targetSessionID)
            ]
            if let reason { fields["reason"] = reason }
            restorePerfRecorder.event("oversight.reconcile", fields: fields)
        }
    #endif

    // MARK: Introspection (diagnostics and tests)

    package func state(for pair: AgentSessionOversightIntent) -> EntryState? {
        entries[pair]?.state
    }

    package var reservationStartCount: Int {
        entries.values.count { $0.didStartReservation }
    }

    #if DEBUG
        package func refusedEstablishmentCount(for pair: AgentSessionOversightIntent) -> Int {
            entries[pair]?.refusedEstablishmentCount ?? 0
        }
    #endif

    // MARK: Pass

    /// Discovery can dirty its own pass. Keep preparation ownership and deduplicate requests
    /// across those restarts, not across independent readiness events.
    private struct DiscoveryWork {
        var owner: (any AgentSessionOversightLaunchCoordinatorDelegate)?
        var prepared: Set<AgentSessionOversightIntent> = []
        var uncertainTargets: Set<UUID> = []
    }

    /// One reconciliation pass over the launch-loaded and close-captured worklist.
    ///
    /// Barriers first, and all of them: a ready store, a host, a non-pending outer topology, and a
    /// *complete current* discovery level for every registered window. Reserving before any of these
    /// would either grant against a half-built window or misclassify a session that simply has not
    /// been described yet.
    private func performPass(work: inout DiscoveryWork) async {
        defer { synchronizeDuplicateWarning() }
        guard !isFrozen,
              storeIsReady,
              topology.admitsAutomaticRestore,
              let delegate,
              // The bridge's freeze is authoritative as well as this coordinator's own: a coordinator
              // created or seeded while a bootstrap was suspended can reach here after the process
              // already froze, and nothing automatic may run then.
              !delegate.launchCoordinatorIsFrozen,
              let host = delegate.launchCoordinatorHost
        else {
            clearDuplicateFlags()
            return
        }
        defer {
            if isFrozen || delegate.launchCoordinatorIsFrozen { clearDuplicateFlags() }
        }
        let discovery = host.agentSessionLinkDiscoveryStates()
        logDiscoveryBarrierChange(discovery)
        // An empty set means no window has registered a level yet — that is "not described", not
        // "nothing to describe".
        // Discovery and dirty-pass exits are transient: retain the last completed census until
        // a successor is available, including across unrelated synchronous entry updates.
        guard discovery.allSatisfy(\.isComplete) else {
            #if DEBUG
                logDiscoveryPendingOnce(discovery)
            #endif
            return
        }
        #if DEBUG
            didLogDiscoveryPending = false
        #endif

        let coverage = host.agentSessionLinkDormantCoverage()
        let canReserve: Bool = if case .settledWithDormantShells = topology {
            coverage?.generation != nil
        } else {
            coverage != nil
        }
        if discovery.isEmpty, coverage?.generation == nil { return }
        func coverageIsCurrent() -> Bool {
            guard host.agentSessionLinkDormantCoverage() == coverage else {
                isDirty = true
                return false
            }
            return true
        }

        var pairs = launchPairOrder
        if topology == .dormantAutoRestoreDisabled {
            // Window restoration is off, so saved links from earlier launches stay inactive.
            // Links this run parked still follow their sessions.
            pairs.removeAll { entries[$0]?.closedReferences.isEmpty != false }
            clearDuplicateFlags()
            if pairs.isEmpty { return }
        }
        let descriptors = host.agentSessionLinkComposeTabDescriptors()
        let candidates = host.agentSessionLinkCandidates()
        var descriptorCounts: [UUID: Int] = [:]
        var placementsBySession: [UUID: Set<ObservedPlacement>] = [:]
        for descriptor in descriptors {
            descriptorCounts[descriptor.sessionID, default: 0] += 1
            placementsBySession[descriptor.sessionID, default: []].insert(
                ObservedPlacement(windowID: descriptor.windowID, workspaceID: descriptor.workspaceID)
            )
        }
        var candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]] = [:]
        for candidate in candidates {
            candidatesBySession[candidate.sessionID, default: []].append(candidate)
        }

        var placementCounts = descriptorCounts
        for (id, count) in coverage?.counts ?? [:] {
            placementCounts[id] = max(descriptorCounts[id] ?? 0, candidatesBySession[id]?.count ?? 0) + count
        }
        for pair in pairs {
            guard var entry = entries[pair] else { continue }
            let duplicate = [pair.observerSessionID, pair.targetSessionID].contains {
                (placementCounts[$0] ?? 0) > 1 || (candidatesBySession[$0]?.count ?? 0) > 1
            }
            if canReserve || duplicate { entry.isBlockedByDuplicate = duplicate }
            entries[pair] = entry
        }

        if canReserve, !discovery.isEmpty {
            requestHydrationForWaitingEntries(
                in: pairs,
                descriptorCounts: descriptorCounts,
                candidatesBySession: candidatesBySession
            )
        }

        var observerRequest: AgentSessionOversightIntent?
        var targets: [AgentSessionOversightIntent] = []

        for pair in pairs {
            guard !isFrozen, !delegate.launchCoordinatorIsFrozen, !isDirty else { return }
            guard var entry = entries[pair] else { continue }
            let observer = pair.observerSessionID
            let target = pair.targetSessionID
            let ids = [observer, target]
            // A formerly active entry requeued after transient rollback failure retains both exact
            // original endpoints and must pass active duplicate & exact-binding checks before any
            // retry can proceed (even while discovery is still settling).
            if entry.state == .waiting,
               entry.parkedReference == nil,
               let pinnedObserver = entry.observerEndpoint,
               let pinnedTarget = entry.targetEndpoint,
               !discovery.isEmpty,
               let reason = activeAuditFailure(
                   pair: pair,
                   observerEndpoint: pinnedObserver,
                   targetEndpoint: pinnedTarget,
                   descriptorCounts: placementCounts,
                   candidatesBySession: candidatesBySession
               )
            {
                loggedUnresolvedPairs.remove(pair)
                restorePerfRecorder.oversightRestoreAttempt(
                    observer: pair.observerSessionID,
                    target: pair.targetSessionID,
                    outcome: .terminal,
                    reason: reason.rawValue
                )
                await retire(pair: pair, reason: reason)
                continue
            }
            if entry.state == .waiting || entry.parkedReference != nil {
                let deleted = ids.contains { deletionStatus($0) == .deleted }
                if !deleted {
                    guard canReserve, let coverage else { continue }
                    if !entry.isBlockedByDuplicate, !isPausedForWorkspaceSwitch(pair: pair),
                       let saved = entry.token?.pair, saved.level == .manage, saved.sourceScopeID != nil,
                       ids.allSatisfy({ deletionStatus($0) == .live })
                    {
                        if coverage.counts[observer] == 1, entry.demandedGeneration != coverage.generation {
                            if observerRequest == nil { observerRequest = saved }
                        } else if !discovery.isEmpty, candidatesBySession[observer]?.count == 1,
                                  candidatesBySession[observer]?.first?.isClosing == false,
                                  candidatesBySession[target] == nil, descriptorCounts[target] == nil,
                                  !work.prepared.contains(pair)
                        {
                            targets.append(saved)
                            continue
                        }
                    }
                    if ids.contains(where: { (coverage.counts[$0] ?? 0) > 0 }) || work.uncertainTargets.contains(target) {
                        continue
                    }
                }
            }
            guard !discovery.isEmpty else { continue }
            if entry.parkedReference != nil {
                guard !entry.isBlockedByDuplicate, ids.allSatisfy({ sessionID in
                    (descriptorCounts[sessionID] == 1 || (sessionID == target && work.owner != nil && work.prepared.contains(pair)))
                        && (candidatesBySession[sessionID] ?? []).count == 1
                        && candidatesBySession[sessionID]?.first?.isClosing == false
                        && deletionStatus(sessionID) == .live
                }) else { continue }
                // Classify without consuming parking: a present candidate may still be hydrating.
                entry.state = .waiting
            }
            switch entry.state {
            case .waiting:
                let disposition = classify(
                    pair: pair,
                    descriptorCounts: descriptorCounts,
                    candidatesBySession: candidatesBySession,
                    placementsBySession: placementsBySession
                )
                if case .wait = disposition {
                    logUnresolvedPairIfNeeded(pair)
                    #if DEBUG
                        logWaitingOnce(pair: pair)
                    #endif
                    continue
                }
                guard coverageIsCurrent() else { return }
                if entry.parkedReference != nil, var current = entries[pair] {
                    current.parkedReference = nil
                    current.didStartReservation = false
                    current.state = .waiting
                    entries[pair] = current
                }
                switch disposition {
                case .wait:
                    continue
                case let .terminal(reason):
                    loggedUnresolvedPairs.remove(pair)
                    restorePerfRecorder.oversightRestoreAttempt(observer: pair.observerSessionID, target: pair.targetSessionID, outcome: .terminal, reason: reason.rawValue)
                    await retire(pair: pair, reason: reason)
                case var .establish(proof):
                    proof.dormantGeneration = coverage?.generation
                    loggedUnresolvedPairs.remove(pair)
                    #if DEBUG
                        logReconcile(pair: pair, outcome: "ready")
                    #endif
                    await establish(pair: pair, proof: proof)
                    guard coverageIsCurrent() else { return }
                }
            case .active:
                // Restored grants are re-audited on every candidate/topology event. A late duplicate,
                // a target that became a child or started closing, a permanent observer-policy loss,
                // and drift of the exact incarnation the grant was issued against all end the entry.
                // Only synchronous window-close capture can preserve and rearm exact saved ownership.
                guard coverageIsCurrent() else { return }
                await auditActiveEntry(
                    pair: pair,
                    descriptorCounts: placementCounts,
                    candidatesBySession: candidatesBySession
                )
            case .establishing, .cleanupPending, .terminal:
                continue
            }
        }

        // Empty discovery permits only positively identified observer demand, never reservation.
        // Never make the event drain wait for a background workspace switch. One demand
        // at a time also bounds construction before the switch permit is acquired.
        if let pair = observerRequest, let generation = coverage?.generation, observerDemand == nil,
           !isDirty, !isFrozen, !delegate.launchCoordinatorIsFrozen, coverageIsCurrent()
        {
            entries[pair]?.demandedGeneration = generation
            observerDemand = Task { [weak self, weak delegate] in
                guard let self else { return }
                defer {
                    observerDemand = nil
                    markDirty()
                }
                guard !isFrozen, !Task.isCancelled, let delegate, !delegate.launchCoordinatorIsFrozen,
                      entries[pair]?.demandedGeneration == generation,
                      delegate.launchCoordinatorHost?.agentSessionLinkDormantCoverage() == coverage else { return }
                _ = await delegate.launchCoordinatorDemandDormantObserver(pair, generation: generation)
            }
        }
        guard !targets.isEmpty, !isDirty, !isFrozen, !delegate.launchCoordinatorIsFrozen,
              coverageIsCurrent() else { return }
        work.owner = delegate
        work.prepared.formUnion(targets)
        let uncertain = await delegate.launchCoordinatorPrepareSavedTargets(targets)
        work.uncertainTargets.formUnion(uncertain)
        // Re-read discovery, coverage and writers while preparation ownership is still held.
        isDirty = true
    }

    /// Requests a passive load for every endpoint a waiting entry is blocked on only because its
    /// background tab has not been hydrated yet.
    ///
    /// Bounded to saved endpoints after restore barriers clear; the host deduplicates loads.
    /// Undescribed, ambiguous, or deleted sessions are left alone:
    /// hydration could not make it restorable, and classification decides its fate as before.
    private func requestHydrationForWaitingEntries(
        in pairs: [AgentSessionOversightIntent],
        descriptorCounts: [UUID: Int],
        candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]]
    ) {
        guard let delegate else { return }
        var requested: Set<UUID> = []
        // A neutral record describes no observer or observed target. Only ordinary
        // session loading (or an independent direction) may hydrate its endpoints.
        for pair in pairs where !pair.isMessages {
            guard entries[pair]?.state == .waiting || entries[pair]?.parkedReference != nil,
                  entries[pair]?.isBlockedByDuplicate == false else { continue }
            for sessionID in [pair.observerSessionID, pair.targetSessionID] {
                guard deletionStatus(sessionID) == .live,
                      (descriptorCounts[sessionID] ?? 0) == 1
                else {
                    continue
                }
                let matches = candidatesBySession[sessionID] ?? []
                let needsHydration = switch matches.count {
                case 0:
                    true
                case 1:
                    switch matches[0].restorationReadiness {
                    case .pending, .unbound: true
                    // An owned creation must finish its configured first save. Loading a missing
                    // payload cannot establish that preparation or authorize its replacement; an
                    // interrupted load requires explicit UI retry.
                    case .creating, .authoritative, .interrupted, .terminal: false
                    }
                default:
                    false
                }
                if needsHydration { requested.insert(sessionID) }
            }
        }
        guard !requested.isEmpty else { return }
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.hydrationRequested",
                fields: ["sessions": String(requested.count)]
            )
        #endif
        delegate.launchCoordinatorRequestHydration(sessionIDs: requested)
    }

    private enum Disposition {
        case wait
        case terminal(AgentSessionOversightLaunchTerminalReason)
        case establish(AgentSessionOversightRestorationProof)
    }

    /// Decision for one waiting pair. Both endpoints must clear every rule.
    ///
    /// Records which endpoints this launch has actually seen, which names a later proven absence as
    /// drift rather than as a session that never arrived.
    private func classify(
        pair: AgentSessionOversightIntent,
        descriptorCounts: [UUID: Int],
        candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]],
        placementsBySession: [UUID: Set<ObservedPlacement>]
    ) -> Disposition {
        // Record presence for both endpoints before any early wait (including a duplicate on the
        // first endpoint), so closing every observed copy still counts as a departure.
        for sessionID in [pair.observerSessionID, pair.targetSessionID]
            where (descriptorCounts[sessionID] ?? 0) > 0 || !(candidatesBySession[sessionID] ?? []).isEmpty
        {
            noteObserved(
                pair: pair,
                sessionID: sessionID,
                placements: placementsBySession[sessionID] ?? []
            )
        }
        // Committed deletion of either endpoint wins even while the other workspace is paused.
        let sessionIDs = [pair.observerSessionID, pair.targetSessionID]
        let deletions = sessionIDs.map(deletionStatus)
        if deletions.contains(.deleted) { return .terminal(.deleted) }
        if deletions.contains(.deleting) || isPausedForWorkspaceSwitch(pair: pair) { return .wait }

        var resolved: [UUID: AgentSessionLinkEndpointCandidate] = [:]
        for sessionID in sessionIDs {
            let descriptorCount = descriptorCounts[sessionID] ?? 0
            let matches = candidatesBySession[sessionID] ?? []

            // Neither copy may be granted, but a waiting, not active, entry can become unique when
            // the extra window closes. Keep waiting on ordinary topology/readiness events and
            // re-prove every establishment fence then; an active entry's audit remains terminal.
            if descriptorCount > 1 || matches.count > 1 { return .wait }

            if descriptorCount == 0, matches.isEmpty {
                // Absence is only terminal when the topology proves the expected windows were all
                // observed. That holds even for an endpoint seen earlier: a tab whose window closed
                // before it loaded may still belong to a saved window that has not come back. The
                // entry waits, possibly for the whole process lifetime, and holds no grant meanwhile.
                guard topology.provesAbsence else { return .wait }
                if entries[pair]?.observedSessions.contains(sessionID) == true {
                    return .terminal(.bindingDrift)
                }
                // There is no managed discovery or hydration request for a Messages
                // endpoint. Its ordinary tab may appear after window restore settles.
                return pair.isMessages ? .wait : .terminal(.missing)
            }
            // A described-but-unhydrated background tab. Waiting here is the entire reason
            // descriptors exist: restoration must never force-hydrate a lazy tab.
            guard let candidate = matches.first else { continue }

            // Candidate construction carries the same transient marker for UI eligibility. Keep the
            // registry check above as the authority because it closes the gap before candidates update.
            if candidate.isDeletionInProgress { return .wait }
            if candidate.isClosing { return .terminal(.ineligible) }
            if !pair.isMessages {
                if sessionID == pair.observerSessionID {
                    guard candidate.isTopLevel, candidate.roleAllowsOutboundMonitoring,
                          !candidate.isMCPControlled, !candidate.isMCPOriginated else { return .terminal(.ineligible) }
                } else if delegate?.launchCoordinatorTargetFailure(for: candidate, observerSessionID: pair.observerSessionID) == .childSession {
                    return .terminal(.ineligible)
                }
            }

            switch candidate.restorationReadiness {
            case .authoritative:
                resolved[sessionID] = candidate
            case let .terminal(_, failure):
                switch failure {
                case .missingPayload:
                    return .terminal(.hydrationFailed)
                case .loadFailed, .sourceRevisionSuperseded:
                    // A failed or superseded load proves no authority, not that the saved intent is gone.
                    // Still inspect the other endpoint for a proven terminal reason.
                    continue
                }
            case .interrupted:
                // Interrupted restoration requires explicit retry; preserve saved intent while checking the peer.
                continue
            case .creating, .pending, .unbound:
                return .wait
            }
        }
        guard let observer = resolved[pair.observerSessionID],
              let target = resolved[pair.targetSessionID],
              let proof = AgentSessionOversightRestorationProof(observer: observer, target: target)
        else {
            return .wait
        }
        if let pinnedObserver = entries[pair]?.observerEndpoint,
           let pinnedTarget = entries[pair]?.targetEndpoint,
           observer.domainEndpoint != pinnedObserver || target.domainEndpoint != pinnedTarget
        {
            return .terminal(.bindingDrift)
        }
        // Directional dictionary keys ignore level; the current token owns the choice.
        let saved = entries[pair]?.token?.pair ?? pair
        if saved.level != .manage, delegate?.launchCoordinatorCommunicationReady(proof) != true {
            return .wait
        }
        return .establish(proof)
    }

    private func noteObserved(
        pair: AgentSessionOversightIntent,
        sessionID: UUID,
        placements: Set<ObservedPlacement>
    ) {
        guard var entry = entries[pair] else { return }
        let inserted = entry.observedSessions.insert(sessionID).inserted
        let updatedPlacements = entry.observedPlacementsBySessionID[sessionID] != placements
        var clearedPause = false
        if let pausedWorkspaceID = entry.workspaceSwitchPausedWorkspacesBySessionID[sessionID],
           placements.contains(where: { $0.workspaceID == pausedWorkspaceID })
        {
            entry.workspaceSwitchPausedWorkspacesBySessionID.removeValue(forKey: sessionID)
            clearedPause = true
        }
        guard inserted || updatedPlacements || clearedPause else { return }
        entry.observedPlacementsBySessionID[sessionID] = placements
        entries[pair] = entry
    }

    /// Why one *active* restored entry may no longer keep its grant, or `nil` when it still may.
    ///
    /// Everything here is a permanent fact. Transient states are deliberately absent: revoking a
    /// healthy restored link because its target is momentarily rebinding would destroy exactly the
    /// relationship this feature exists to keep.
    private func activeAuditFailure(
        pair: AgentSessionOversightIntent,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        descriptorCounts: [UUID: Int],
        candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]]
    ) -> AgentSessionOversightLaunchTerminalReason? {
        // Committed wins even when the other endpoint is transiently deleting. Returning early for
        // `.inProgress` would otherwise skip a committed tombstone on the second endpoint.
        for sessionID in [pair.observerSessionID, pair.targetSessionID]
            where deletionStatus(sessionID) == .deleted
        {
            return .deleted
        }
        if [pair.observerSessionID, pair.targetSessionID].contains(where: {
            deletionStatus($0) == .deleting
        }) {
            return nil
        }
        for sessionID in [pair.observerSessionID, pair.targetSessionID] {
            let matches = candidatesBySession[sessionID] ?? []
            if (descriptorCounts[sessionID] ?? 0) > 1 || matches.count > 1 {
                return .ambiguousDuplicate
            }
        }
        guard let observer = (candidatesBySession[pair.observerSessionID] ?? [])
            .first(where: { $0.domainEndpoint == observerEndpoint }),
            let target = (candidatesBySession[pair.targetSessionID] ?? [])
            .first(where: { $0.domainEndpoint == targetEndpoint })
        else {
            return .bindingDrift
        }
        // For Messages neither UUID is the observer. Temporary role, tool or Computer
        // Use exclusion withdraws peer visibility through the eligibility index only.
        if pair.isMessages { return observer.isClosing || target.isClosing ? .ineligible : nil }
        if !observer.isTopLevel || observer.isClosing { return .ineligible }
        if !observer.roleAllowsOutboundMonitoring || observer.isMCPControlled || observer.isMCPOriginated {
            return .ineligible
        }
        if target.isClosing || delegate?.launchCoordinatorTargetFailure(for: target, observerSessionID: pair.observerSessionID) == .childSession { return .ineligible }
        return nil
    }

    /// Re-audits one active restored entry, revoking the **exact** generation it was granted.
    private func auditActiveEntry(
        pair: AgentSessionOversightIntent,
        descriptorCounts: [UUID: Int],
        candidatesBySession: [UUID: [AgentSessionLinkEndpointCandidate]]
    ) async {
        guard let entry = entries[pair],
              let observerEndpoint = entry.observerEndpoint,
              let targetEndpoint = entry.targetEndpoint
        else {
            return
        }
        guard let reason = activeAuditFailure(
            pair: pair,
            observerEndpoint: observerEndpoint,
            targetEndpoint: targetEndpoint,
            descriptorCounts: descriptorCounts,
            candidatesBySession: candidatesBySession
        ) else {
            return
        }
        var audited = entry
        // Recorded before the revocation so the revocation's own notice cannot relabel this ending as
        // a generic lifecycle revocation, and so a concurrent pass cannot re-audit the same entry.
        audited.state = .terminal(reason)
        entries[pair] = audited
        #if DEBUG
            logReconcile(pair: pair, outcome: "audited", reason: reason.rawValue)
        #endif
        if let reference = entry.reference, let delegate {
            // Security never waits for disk: the exact generation is revoked first, and the durable
            // removal that follows is expected-token.
            await delegate.launchCoordinatorRevoke(reference: reference)
        }
        // Runtime-only revocation: recheck durable ownership after the authority hop.
        guard let settled = entries[pair], settled.token != nil,
              settled.reference == entry.reference, settled.state == .terminal(reason),
              settled.assertionGeneration == entry.assertionGeneration,
              settled.closedReferences == entry.closedReferences
        else { return }
        await retire(pair: pair, reason: reason)
    }

    private func establish(
        pair: AgentSessionOversightIntent,
        proof: AgentSessionOversightRestorationProof
    ) async {
        guard let delegate, var entry = entries[pair] else { return }
        // A refusal budget is spent per exact endpoint state. Changed endpoints are new evidence, so a
        // pair is never locked out for the rest of the launch by refusals of an earlier incarnation.
        if entry.didStartReservation, entry.refusedEstablishmentCount >= Self.maxAutomaticEstablishmentAttempts,
           let lastRefusedProof = entry.lastRefusedProof, lastRefusedProof != proof
        {
            entry.didStartReservation = false
            entry.refusedEstablishmentCount = 0
        }
        // At-most-once is enforced by launch-entry state, not by the bridge's task table: a joined
        // task would satisfy the table while still counting as a second automatic reservation.
        guard !entry.didStartReservation else { return }
        entry.didStartReservation = true
        entry.state = .establishing
        entries[pair] = entry
        let token = entry.token

        let result = await delegate.launchCoordinatorEstablish(
            pair: pair,
            token: token,
            assertedAt: entry.assertionGeneration,
            proof: proof
        )
        let outcome = result.outcome
        switch outcome {
        case .added, .alreadyLinked:
            restorePerfRecorder.oversightRestoreAttempt(observer: pair.observerSessionID, target: pair.targetSessionID, outcome: .restored)
        case let .failed(reason):
            restorePerfRecorder.oversightRestoreAttempt(observer: pair.observerSessionID, target: pair.targetSessionID, outcome: .blocked, reason: reason.rawValue)
        case .rejected:
            restorePerfRecorder.oversightRestoreAttempt(observer: pair.observerSessionID, target: pair.targetSessionID, outcome: .blocked)
        }

        guard var settled = entries[pair], settled.state == .establishing else { return }
        switch outcome {
        case .added, .alreadyLinked:
            settled.state = .active
            // Retained so this entry can be re-audited and, if it must end, revoked at exactly the
            // generation it was granted rather than by session UUID.
            settled.observerEndpoint = result.observerEndpoint
            settled.targetEndpoint = result.targetEndpoint
            settled.reference = result.reference
            entries[pair] = settled
            #if DEBUG
                if case .added = outcome {
                    logReconcile(pair: pair, outcome: "activated")
                } else {
                    logReconcile(pair: pair, outcome: "existing")
                }
            #endif
        case .failed, .rejected:
            // A refused establishment grants nothing, and it is never proof that the saved pair is
            // gone: at launch the shared path routinely refuses transiently (an endpoint still
            // hydrating or rebinding, a superseded hydration proof, a closing or retiring endpoint,
            // a transient observer eligibility input). Deleting here erased user-created links on
            // ordinary restarts. Only `classify` may end this launch's attempt, and only on a proven
            // fact (deleted, missing under a fully observed topology, ineligible, terminal hydration).
            // A waiting entry blocked by a duplicate waits for topology to settle instead.
            settled.state = .waiting
            guard !isFrozen else {
                entries[pair] = settled
                return
            }
            if settled.lastRefusedProof != proof {
                settled.lastRefusedProof = proof
                settled.refusedEstablishmentCount = 0
            }
            settled.refusedEstablishmentCount += 1
            if settled.refusedEstablishmentCount < Self.maxAutomaticEstablishmentAttempts {
                // Rearm one bounded retry. No immediate re-pass: the retry runs on the next
                // readiness or topology event, so a transient refusal cannot burn the budget
                // back-to-back. That pass reclassifies first, so a permanent cause retires with its
                // real reason and a transient one waits for the event that settles it.
                settled.didStartReservation = false
            }
            // Otherwise this endpoint state's budget is spent; a changed endpoint earns a fresh one, and
            // the intent stays durable for the next launch either way.
            entries[pair] = settled
            #if DEBUG
                logReconcile(pair: pair, outcome: "refused")
            #endif
        }
    }

    /// Automatic establishment attempts per launch entry. Bounded so a persistently refusing path
    /// cannot spin; exhaustion preserves intent rather than deleting it.
    package static let maxAutomaticEstablishmentAttempts = 3

    /// Terminalizes one entry, removing exactly its own durable token only for committed deletion.
    private func retire(
        pair: AgentSessionOversightIntent,
        reason: AgentSessionOversightLaunchTerminalReason
    ) async {
        guard !isFrozen, let delegate, !delegate.launchCoordinatorIsFrozen, var entry = entries[pair]
        else {
            return
        }
        guard let token = entry.token, reason.removesDurableIntent else {
            entry.parkedReference = nil
            entry.closedReferences.removeAll()
            entry.state = .terminal(reason)
            entries[pair] = entry
            #if DEBUG
                logReconcile(pair: pair, outcome: "terminal", reason: reason.rawValue)
            #endif
            reportTerminalSummaryIfNeeded(reason: reason)
            return
        }
        entry.state = .terminal(reason)
        entries[pair] = entry
        let assertion = entry.assertionGeneration
        let receipt = await delegate.launchCoordinatorRemoveIntent(
            pair: pair,
            token: token,
            assertedAt: assertion
        )
        guard var settled = entries[pair] else { return }
        // An explicit Add that landed while this removal was in flight reasserted the pair under the
        // same durable token. The store compared this retirement out; recording it as terminal would
        // still strand a live interactive link behind a finished entry.
        guard settled.assertionGeneration == assertion, settled.token == token,
              settled.state == entry.state, settled.closedReferences == entry.closedReferences,
              settled.parkedReference == nil
        else { return }
        @AgentSessionActor func recordTerminalSettlement() {
            settled.state = .terminal(reason)
            settled.token = nil
            settled.reference = nil
            settled.parkedReference = nil
            settled.closedReferences.removeAll()
            entries[pair] = settled
            #if DEBUG
                logReconcile(pair: pair, outcome: "terminal", reason: reason.rawValue)
            #endif
        }
        switch receipt.outcome {
        case .applied, .unchanged, .absent:
            recordTerminalSettlement()
            reportTerminalSummaryIfNeeded(reason: reason)
        case .tokenMismatch:
            // A generation mismatch is the store proving this retirement is stale. The explicit Add
            // will hand the entry to the interactive path; do not pre-emptively terminalize it.
            guard receipt.assertionGeneration == assertion else { return }
            recordTerminalSettlement()
        // Token mismatch proves no removal. Do not report that the saved row was removed.
        case .writeFailed, .blocked:
            // Suppressed for this launch and recorded token-qualified, so no topology event retries
            // it and no stale receipt can later delete a reasserted intent.
            settled.state = .cleanupPending(token)
            entries[pair] = settled
            #if DEBUG
                logReconcile(pair: pair, outcome: "cleanup_pending", reason: reason.rawValue)
            #endif
            delegate.launchCoordinatorReportWarning(
                id: AgentSessionOversightWarningID.cleanupFailed,
                message: AgentSessionOversightPersistenceCopy.automaticCleanupFailed
            )
        }
    }

    /// Lasting restoration barriers invalidate the presentation condition, not saved intent.
    private func clearDuplicateFlags() {
        for pair in launchPairOrder {
            entries[pair]?.isBlockedByDuplicate = false
        }
    }

    /// A transient, identifier-free projection over the bounded launch worklist.
    private func synchronizeDuplicateWarning() {
        guard let delegate else { return }
        let isWaiting = entries.values.contains {
            $0.isBlockedByDuplicate && ($0.state == .waiting || $0.parkedReference != nil)
        }
        guard isWaiting != wasDuplicateBlocked else { return }
        wasDuplicateBlocked = isWaiting
        if isWaiting {
            delegate.launchCoordinatorReportWarning(
                id: AgentSessionOversightWarningID.duplicateWaiting,
                message: AgentSessionOversightPersistenceCopy.duplicateWaiting
            )
        } else {
            delegate.launchCoordinatorClearWarning(id: AgentSessionOversightWarningID.duplicateWaiting)
        }
    }

    /// One aggregate summary per disposition per launch. Never names a session.
    private func reportTerminalSummaryIfNeeded(reason: AgentSessionOversightLaunchTerminalReason) {
        let removed = reason.removesDurableIntent
        let id = removed
            ? AgentSessionOversightWarningID.deletedRestoration
            : AgentSessionOversightWarningID.terminalRestoration
        guard reportedTerminalSummaryIDs.insert(id).inserted else { return }
        delegate?.launchCoordinatorReportWarning(
            id: id,
            message: removed
                ? AgentSessionOversightPersistenceCopy.deletedRestorationSummary
                : AgentSessionOversightPersistenceCopy.terminalRestorationSummary
        )
    }
}
