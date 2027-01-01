import Foundation

/// Revocable evidence, issued and revoked only by the app's single authorization owner, that an
/// observer's links are authorized at every capability (Overseer full access). The link authority only
/// reads membership here; it never infers full access from grants, settings, or arguments. Stored link
/// capabilities are never changed. Process-local and never persisted.
package final class DomainAgentSessionLinkCapabilityElevation: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [UUID: UUID] = [:]

    package init() {}

    package func elevate(observer: UUID) {
        lock.withLock {
            if observers[observer] == nil {
                observers[observer] = UUID()
            }
        }
    }

    package func revokeAll() {
        lock.withLock { observers.removeAll() }
    }

    package func isElevated(observer: UUID) -> Bool {
        token(for: observer) != nil
    }

    func token(for observer: UUID) -> UUID? {
        lock.withLock { observers[observer] }
    }

    /// Verifies every required elevation under one nonrecursive lock acquisition.
    func withVerifiedElevations<T>(
        _ checks: [(observer: UUID, elevationID: UUID)],
        _ body: () throws -> T
    ) rethrows -> T? {
        try lock.withLock {
            for check in checks {
                guard observers[check.observer] == check.elevationID else { return nil }
            }
            return try body()
        }
    }
}

/// Process-wide, never-persisted authority for cross-window Agent session oversight links.
///
/// This actor is the single execution-time choke point for every oversight operation. It owns link
/// records, link generations, target change sequences, waiters, opaque read cursors, send
/// idempotency reservations, revocation, and two-phase shutdown. It has no app, UI, or feature-layer
/// dependency: each window bridge maps its own live bindings into
/// `DomainAgentSessionLinkEndpointIdentity` values and revalidates them on every operation.
///
/// Invariants enforced here:
/// - UUID knowledge is never authority; only an activated grant authorizes an operation.
/// - At most one active link per `(observer session incarnation, target session incarnation)` pair.
/// - Multiple independent observers may oversee one target; there is no artificial link-count cap.
/// - A revoked link ID/generation never resurrects; re-adding creates a new ID and generation.
/// - Grant capabilities are fixed at creation and never inferred from role or parentage. New links
///   are managed; an explicitly restricted live grant is not silently upgraded.
/// - Ordinary explicit links have no date-based expiry. A derived exact-target link also requires
///   its owning user consent to remain live; storage availability is never an input.
package actor DomainAgentSessionLinkAuthority {
    #if DEBUG
        /// W0(d) feasibility only, not a product metric, cache or decision input.
        package struct TestScanMeasurement {
            package enum Kind { case inboundInventory, presentationSnapshot }
            package let kind: Kind
            package let recordVisits: Int
            package let elapsed: Duration
        }

        private var test_scanObserver: (@Sendable (TestScanMeasurement) -> Void)?

        package func test_observeScans(_ observer: (@Sendable (TestScanMeasurement) -> Void)?) {
            test_scanObserver = observer
        }
    #endif

    private var scopeConsent: DomainDelegationScopeLinkConsent?
    private var capabilityElevation: DomainAgentSessionLinkCapabilityElevation?

    /// Installs the single app decision owner's read-only input, never a second authority owner.
    /// Same-owner reinstalls are O(1) idempotent no-ops so they never wipe unrelated observers'
    /// elapsed deadlines or scan all scoped observers on every scoped add.
    package func installScopeConsent(_ consent: DomainDelegationScopeLinkConsent) -> Bool {
        if scopeConsent === consent {
            return true
        }
        guard scopeConsent == nil else { return false }
        scopeConsent = consent
        let date = now()
        for observer in outboundScopesByObserver.keys {
            syncOutboundFreshness(for: observer, at: date)
        }
        for target in inboundScopesByTarget.keys {
            syncInboundFreshness(for: target, at: date)
        }
        return true
    }

    private func hasSourceConsent(scopeID: UUID?, observer: UUID, target: UUID) -> Bool {
        guard let scopeID else { return true }
        return scopeConsent?.permits(scopeID: scopeID, observer: observer, target: target, at: now()) == true
    }

    private func hasSourceConsent(_ grant: DomainAgentSessionLinkGrant) -> Bool {
        hasSourceConsent(scopeID: grant.sourceScopeID, observer: grant.observer.sessionID, target: grant.target.sessionID)
    }

    /// The capabilities a grant authorizes now: its stored capabilities, or every capability while the
    /// app's authorization owner has elevated this observer (`DomainAgentSessionLinkCapabilityElevation`).
    /// The stored grant is never upgraded; revoking the elevation removes it from every fence at once.
    private func effectiveCapabilities(of grant: DomainAgentSessionLinkGrant) -> Set<DomainAgentSessionLinkCapability> {
        guard grant.isObservation else { return [] }
        guard capabilityElevation?.isElevated(observer: grant.observer.sessionID) == true else {
            return grant.capabilities
        }
        return Set(DomainAgentSessionLinkCapability.allCases)
    }

    package func installCapabilityElevation(_ elevation: DomainAgentSessionLinkCapabilityElevation) {
        capabilityElevation = elevation
    }

    package func revokeLinks(sourceScopeIDs: Set<UUID>) -> [DomainAgentSessionLinkRevocationNotice] {
        var ids: Set<UUID> = []
        for pair in communication.scopedPairs {
            for id in communication.ids[pair] ?? [] {
                if let scope = links[id]?.grant.sourceScopeID, sourceScopeIDs.contains(scope) {
                    ids.insert(id)
                }
            }
        }
        pendingReservations = pendingReservations.filter { _, pending in
            guard let scope = pending.sourceScopeID else { return true }
            return !sourceScopeIDs.contains(scope)
        }
        return revokeLinks(withIDs: ids, reason: .userRequested)
    }

    // MARK: - Bounds

    /// Bounded opaque read-cursor records per link (LRU). Evicted handles return `cursor_expired`.
    package static let readCursorsPerLinkLimit = 64
    /// Bounded wait-cursor records per link (LRU). Evicted handles return `cursor_expired`.
    package static let waitCursorsPerLinkLimit = 64
    /// Multi-target `poll`/`wait` fan-out cap. This bounds one call, not the number of active links.
    package static let waitFanOutLimit = 32
    /// At most this many uncommitted-or-committed sends may be settling authority-wide.
    package static let inFlightSendLimit = 16
    /// At most this many settled outcomes are retained across active link generations.
    package static let retainedSendOutcomeLimit = 4096
    /// Bounded recent-revocation projection per endpoint incarnation for explanatory UI.
    package static let recentRevocationNoticesPerEndpoint = 5
    /// Bounded number of endpoint incarnations retaining notices, evicted oldest-write-first.
    ///
    /// Notices are keyed by exact incarnation rather than by session UUID, so a long-lived process
    /// accumulates a bucket per dead incarnation that nothing will ever read or dismiss. The bound is
    /// what keeps that key space from growing without limit.
    package static let recentRevocationNoticeEndpointLimit = 64
    /// Maximum observer UUID candidates disclosed when an attention request omits its selector.
    ///
    /// The authority may hold any number of inbound links. Bounding this diagnostic projection keeps
    /// one ambiguous request from turning that authority into an unbounded inventory surface.
    package static let requestAttentionObserverCandidateLimit = 16

    // MARK: - Inverse attention authorization

    /// Capability-free proof that one exact target may enqueue an attention occurrence for one exact
    /// observer link generation.
    ///
    /// This is deliberately not `DomainAgentSessionLinkLease`: that lease represents an
    /// observer-origin monitor operation and carries a monitor capability. An attention request runs in
    /// the inverse direction, and the exact active grant is its whole authority.
    package struct RequestAttentionAuthorization: Hashable {
        package let runtimeID: UUID
        package let runtimeGeneration: UInt64
        package let reference: DomainAgentSessionLinkReference
        package let observer: DomainAgentSessionLinkEndpointIdentity
        package let target: DomainAgentSessionLinkEndpointIdentity
        /// The caller's selector, retained so validation can re-prove the same cardinality after a
        /// suspension. `nil` means the chosen grant must still be the sole live inbound grant.
        package let requestedObserverSessionID: UUID?
        /// Revision the observer-local reducer must already be baselined against before it stores the
        /// occurrence.
        package let observerLinkSetRevision: UInt64
        /// Fences changes to the target's inbound grant set between authorization and reducer mutation.
        package let targetLinkSetRevision: UInt64

        fileprivate init(
            runtimeID: UUID,
            runtimeGeneration: UInt64,
            reference: DomainAgentSessionLinkReference,
            observer: DomainAgentSessionLinkEndpointIdentity,
            target: DomainAgentSessionLinkEndpointIdentity,
            requestedObserverSessionID: UUID?,
            observerLinkSetRevision: UInt64,
            targetLinkSetRevision: UInt64
        ) {
            self.runtimeID = runtimeID
            self.runtimeGeneration = runtimeGeneration
            self.reference = reference
            self.observer = observer
            self.target = target
            self.requestedObserverSessionID = requestedObserverSessionID
            self.observerLinkSetRevision = observerLinkSetRevision
            self.targetLinkSetRevision = targetLinkSetRevision
        }
    }

    package enum RequestAttentionAuthorizationError: Error, Equatable {
        /// Indistinguishable absence, stale routing, or authorization denial.
        case denied
        /// More than one exact live grant can satisfy the request.
        ///
        /// Candidate UUIDs are returned only for an omitted selector. An explicit UUID ambiguity uses
        /// an empty array so it cannot enumerate any other observer.
        case ambiguousObserver(
            candidateObserverSessionIDs: [UUID],
            omittedCandidateCount: Int
        )
        case runtimeShuttingDown
    }

    // MARK: - Internal records

    private struct LinkRecord {
        let revocationFence = DomainAgentSessionLinkRevocationFence()
        var grant: DomainAgentSessionLinkGrant
        /// Authority revision at activation. Used so a stale lifecycle observation cannot revoke a
        /// link that was activated after that observation was taken.
        var activationAuthorityRevision: UInt64
        var readCursors: [String: DomainAgentSessionLinkReadCursorState] = [:]
        var readCursorOrder: [String] = []
        var waitCursors: [String: UInt64] = [:]
        var waitCursorOrder: [String] = []
        /// At most one active waiter per link generation.
        var activeWaiterID: UUID?
    }

    private enum RequestAttentionSelection {
        case selected(LinkRecord)
        case denied
        case ambiguous(candidateObserverSessionIDs: [UUID], omittedCandidateCount: Int)
    }

    private struct TargetRecord {
        var endpoint: DomainAgentSessionLinkEndpointIdentity
        var snapshot: DomainAgentSessionObservationSnapshot
        var runFacts: AgentRunQuietFacts?
        var changeSequence: UInt64
        /// Only publications strictly newer than this mark are accepted.
        var sourcePublicationHighWater: UInt64
        var inboundLinkIDs: Set<UUID> = []
    }

    private struct WaitRegistration {
        let reference: DomainAgentSessionLinkReference
        let targetSessionID: UUID
        let baselineChangeSequence: UInt64
    }

    private struct Waiter {
        let id: UUID
        let observerSessionID: UUID
        let observerInput: DomainAgentSessionLinkWaitInput?
        let predicate: DomainAgentSessionLinkWaitPredicate
        let registrations: [WaitRegistration]
        let continuation: CheckedContinuation<DomainAgentSessionLinkWaitResult, Never>
        let timeoutTask: Task<Void, Never>?
    }

    private struct SendLedgerKey: Hashable {
        let linkID: UUID
        let linkGeneration: UInt64
        let idempotencyKey: String
    }

    private enum RetainedReceipt {
        case send(DomainAgentSessionLinkSendReceipt)
        case stop(DomainAgentSessionLinkStopReceipt)
    }

    private struct SendLedgerEntry {
        let lease: DomainAgentSessionLinkLease
        let managementElevationID: UUID?
        let reservation: DomainAgentSessionLinkSendReservation
        var isCommitted: Bool
        var receipt: RetainedReceipt?
        /// Terminal tombstone: the delivery's durable outcome could not be determined, so this key is
        /// permanently spent and has no receipt to replay.
        var isIndeterminate: Bool = false

        var isSettled: Bool {
            receipt != nil || isIndeterminate
        }
    }

    // MARK: - State

    private let runtimeID: UUID
    private let baseLifecycleGeneration: UInt64
    private let now: @Sendable () -> Date

    private var runtimeGenerationOffset: UInt64 = 0
    private var authorityRevision: UInt64 = 0
    private var nextLinkGeneration: UInt64 = 1
    private var isDraining = false
    private var isShutDown = false

    private var links: [UUID: LinkRecord] = [:]
    private var communication = DomainAgentSessionCommunicationIndex()
    package nonisolated let communicationReadiness = DomainAgentSessionCommunicationReadiness()
    private var lastReadinessSample: [UUID: UInt64] = [:]
    private var pairReservations: [DomainAgentSessionLinkPairKey: DomainAgentSessionLinkPairReservation] = [:]
    private var activeObservers: Set<DomainAgentSessionLinkEndpointIdentity> = []
    private struct AuthorizationKey: Hashable {
        let observer: DomainAgentSessionLinkEndpointIdentity
        let targetSessionID: UUID
    }

    // Derived at activation/revocation, never discovered during authorization. A duplicate pair
    // fails closed until ordinary lifecycle removal resolves it.
    private var authorizationLinks: [AuthorizationKey: Set<UUID>] = [:]
    private var outboundLinksByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
    private struct ScopeFreshnessCache: Equatable {
        var consentRevision: UInt64
        var earliestExpiry: Date?
        var earliestExpiryScopeID: UUID?
        var allScopesConsented: Bool
    }

    private struct ScopedLinkBucket {
        #if DEBUG
            private final class UniquenessToken {}
            private var test_uniquenessToken = UniquenessToken()
        #endif

        struct InsertResult {
            let wasEmpty: Bool
            let becameMultiple: Bool
            let cachedPermitsMultipleTargets: Bool
            let cachedConsentRevision: UInt64
            let targetRequirement: DomainDelegationScopeLinkConsent.ScopeTargetRequirement
            let singlePeerSessionID: UUID?
            #if DEBUG
                let wasNonUnique: Bool
            #endif
        }

        struct RemoveResult {
            let becameEmpty: Bool
            let becameSingle: Bool
            #if DEBUG
                let wasNonUnique: Bool
            #endif
        }

        var countsByPeerSessionID: [UUID: Int] = [:]
        var totalCount: Int = 0
        var cachedPermitsMultipleTargets: Bool = false
        var cachedConsentRevision: UInt64 = 0

        mutating func insert(peerSessionID: UUID) -> InsertResult {
            #if DEBUG
                let wasNonUnique = !isKnownUniquelyReferenced(&test_uniquenessToken)
            #endif
            let wasEmpty = totalCount == 0
            let previousPeerCount = countsByPeerSessionID.count
            countsByPeerSessionID[peerSessionID, default: 0] += 1
            totalCount += 1
            let becameMultiple = previousPeerCount == 1 && countsByPeerSessionID.count == 2
            #if DEBUG
                return InsertResult(
                    wasEmpty: wasEmpty,
                    becameMultiple: becameMultiple,
                    cachedPermitsMultipleTargets: cachedPermitsMultipleTargets,
                    cachedConsentRevision: cachedConsentRevision,
                    targetRequirement: targetRequirement,
                    singlePeerSessionID: singlePeerSessionID,
                    wasNonUnique: wasNonUnique
                )
            #else
                return InsertResult(
                    wasEmpty: wasEmpty,
                    becameMultiple: becameMultiple,
                    cachedPermitsMultipleTargets: cachedPermitsMultipleTargets,
                    cachedConsentRevision: cachedConsentRevision,
                    targetRequirement: targetRequirement,
                    singlePeerSessionID: singlePeerSessionID
                )
            #endif
        }

        mutating func remove(peerSessionID: UUID) -> RemoveResult {
            #if DEBUG
                let wasNonUnique = !isKnownUniquelyReferenced(&test_uniquenessToken)
            #endif
            guard totalCount > 0 else {
                #if DEBUG
                    return RemoveResult(becameEmpty: true, becameSingle: false, wasNonUnique: wasNonUnique)
                #else
                    return RemoveResult(becameEmpty: true, becameSingle: false)
                #endif
            }
            let previousPeerCount = countsByPeerSessionID.count
            totalCount -= 1
            if let current = countsByPeerSessionID[peerSessionID] {
                if current <= 1 {
                    countsByPeerSessionID.removeValue(forKey: peerSessionID)
                } else {
                    countsByPeerSessionID[peerSessionID] = current - 1
                }
            }
            let becameEmpty = totalCount == 0
            let becameSingle = previousPeerCount == 2 && countsByPeerSessionID.count == 1
            #if DEBUG
                return RemoveResult(becameEmpty: becameEmpty, becameSingle: becameSingle, wasNonUnique: wasNonUnique)
            #else
                return RemoveResult(becameEmpty: becameEmpty, becameSingle: becameSingle)
            #endif
        }

        var singlePeerSessionID: UUID? {
            countsByPeerSessionID.count == 1 ? countsByPeerSessionID.keys.first : nil
        }

        var targetRequirement: DomainDelegationScopeLinkConsent.ScopeTargetRequirement {
            if let single = singlePeerSessionID {
                return .single(single)
            }
            return .multiple
        }
    }

    /// Incremental scoped observation grant buckets per `(observer, scopeID)` and `(target, scopeID)`.
    /// Unscoped grants (`sourceScopeID == nil`) never touch these maps or trigger freshness syncs.
    private var outboundScopesByObserver: [DomainAgentSessionLinkEndpointIdentity: [UUID: ScopedLinkBucket]] = [:]
    private var outboundFreshnessByObserver: [DomainAgentSessionLinkEndpointIdentity: ScopeFreshnessCache] = [:]
    private var inboundScopesByTarget: [DomainAgentSessionLinkEndpointIdentity: [UUID: ScopedLinkBucket]] = [:]
    private var inboundFreshnessByTarget: [DomainAgentSessionLinkEndpointIdentity: ScopeFreshnessCache] = [:]
    private var pendingReservations: [UUID: DomainAgentSessionLinkPendingReservation] = [:]
    private var targets: [UUID: TargetRecord] = [:]
    /// Monotonic per-target-session change sequence that survives target record replacement.
    private var nextChangeSequenceBySession: [UUID: UInt64] = [:]
    private var observerLinkSetRevisions: [UUID: UInt64] = [:]
    /// Inbound membership revision per target session. Kept separate from the observer revision so a
    /// target that is also an observer elsewhere cannot have the two counters alias each other.
    private var targetLinkSetRevisions: [UUID: UInt64] = [:]
    /// Keyed by exact endpoint incarnation, never by session UUID: a duplicate live incarnation of
    /// one session UUID was granted nothing and must not be handed another incarnation's notices.
    private var recentRevocationNotices:
        [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkRevocationNotice]] = [:]
    /// Write order of `recentRevocationNotices`, oldest first, so the endpoint bound evicts
    /// deterministically.
    private var recentRevocationNoticeOrder: [DomainAgentSessionLinkEndpointIdentity] = []

    private var waiters: [UUID: Waiter] = [:]
    private var localInputGenerations: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
    private var sendLedger: [SendLedgerKey: SendLedgerEntry] = [:]
    private var sendLedgerOrder: [SendLedgerKey] = []
    private var subscribers: [UUID: AsyncStream<DomainAgentSessionLinkChangeEvent>.Continuation] = [:]

    package init(
        identity: DomainRuntimeIdentity,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        runtimeID = identity.runtimeID
        baseLifecycleGeneration = identity.lifecycleGeneration
        self.now = now
    }

    /// Runtime generation every lease and cursor is fenced against. Advancing it invalidates all
    /// previously issued tokens.
    package var runtimeGeneration: UInt64 {
        baseLifecycleGeneration &+ runtimeGenerationOffset
    }

    package func snapshot() -> DomainAgentSessionLinkAuthoritySnapshot {
        DomainAgentSessionLinkAuthoritySnapshot(
            runtimeGeneration: runtimeGeneration,
            authorityRevision: authorityRevision,
            isDraining: isDraining,
            isShutDown: isShutDown,
            activeLinkCount: links.count,
            pendingReservationCount: pendingReservations.count,
            observedTargetCount: targets.count,
            parkedWaiterCount: waiters.count,
            readCursorCount: links.values.reduce(0) { $0 + $1.readCursors.count },
            inFlightSendCount: sendLedger.values.count(where: { !$0.isSettled }),
            retainedSendOutcomeCount: sendLedger.values.filter(\.isSettled).count
        )
    }

    /// Directional bookkeeping only. Retirement must also use hasOtherRelationship
    /// to see independent neutral evidence and stale incarnations.
    package func relationshipInventories(
        forSessionID sessionID: UUID
    ) -> (inbound: DomainAgentSessionLinkInventory, outbound: DomainAgentSessionLinkInventory) {
        (links(forTarget: sessionID), links(forObserver: sessionID))
    }

    // MARK: - Change feed

    /// Identity/revision-only change feed. Consumers refetch an authoritative snapshot.
    package func changeEvents() -> AsyncStream<DomainAgentSessionLinkChangeEvent> {
        let subscriberID = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            if isShutDown {
                continuation.finish()
                return
            }
            subscribers[subscriberID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(subscriberID) }
            }
        }
    }

    private func removeSubscriber(_ subscriberID: UUID) {
        subscribers.removeValue(forKey: subscriberID)
    }

    private func publish(_ event: DomainAgentSessionLinkChangeEvent) {
        for continuation in subscribers.values {
            continuation.yield(event)
        }
    }

    @discardableResult
    private func advanceAuthorityRevision() -> UInt64 {
        authorityRevision &+= 1
        return authorityRevision
    }

    @discardableResult
    private func advanceObserverLinkSetRevision(_ observerSessionID: UUID) -> UInt64 {
        let next = (observerLinkSetRevisions[observerSessionID] ?? 0) &+ 1
        observerLinkSetRevisions[observerSessionID] = next
        communicationReadiness.recordOutboundLinkSetRevision(next, for: observerSessionID)
        return next
    }

    private func outboundScopeRequirements(
        for observer: DomainAgentSessionLinkEndpointIdentity,
        buckets: [UUID: ScopedLinkBucket]
    ) -> [DomainDelegationScopeLinkConsent.ScopeFreshnessRequirement] {
        buckets.map { scopeID, bucket in
            .init(scopeID: scopeID, observer: observer.sessionID, target: bucket.targetRequirement)
        }
    }

    private func inboundScopeRequirements(
        for target: DomainAgentSessionLinkEndpointIdentity,
        buckets: [UUID: ScopedLinkBucket]
    ) -> [DomainDelegationScopeLinkConsent.ScopeFreshnessRequirement] {
        buckets.map { scopeID, bucket in
            .init(scopeID: scopeID, observer: bucket.singlePeerSessionID, target: .single(target.sessionID))
        }
    }

    @discardableResult
    private func syncOutboundFreshness(
        for observer: DomainAgentSessionLinkEndpointIdentity,
        at sampledDate: Date? = nil
    ) -> ScopeFreshnessCache? {
        #if DEBUG
            test_outboundFreshnessSyncCalls += 1
        #endif
        guard let scopeBuckets = outboundScopesByObserver[observer], !scopeBuckets.isEmpty else {
            outboundFreshnessByObserver.removeValue(forKey: observer)
            communicationReadiness.recordOutboundFreshness(for: observer, oldestConsentRevision: nil, earliestExpiry: nil)
            return nil
        }
        #if DEBUG
            test_outboundFreshnessScopeVisits += scopeBuckets.count
        #endif
        let date = sampledDate ?? now()
        let requirements = outboundScopeRequirements(for: observer, buckets: scopeBuckets)
        let snapshot = scopeConsent?.freshnessSnapshot(scopeRequirements: requirements, at: date)
        let cache = ScopeFreshnessCache(
            consentRevision: snapshot?.revision ?? 0,
            earliestExpiry: snapshot?.earliestExpiry,
            earliestExpiryScopeID: snapshot?.earliestExpiryScopeID,
            allScopesConsented: (snapshot?.activeGrantCount ?? 0) == scopeBuckets.count
        )
        outboundFreshnessByObserver[observer] = cache
        communicationReadiness.recordOutboundFreshness(
            for: observer,
            oldestConsentRevision: cache.consentRevision,
            earliestExpiry: cache.earliestExpiry
        )
        return cache
    }

    @discardableResult
    private func insertOutboundScopeFreshness(
        observer: DomainAgentSessionLinkEndpointIdentity,
        scopeID: UUID,
        targetRequirement: DomainDelegationScopeLinkConsent.ScopeTargetRequirement
    ) -> (permitsMultipleTargets: Bool, consentRevision: UInt64) {
        let date = now()
        guard let scopeConsent else {
            syncOutboundFreshness(for: observer, at: date)
            return (false, 0)
        }
        #if DEBUG
            test_outboundFreshnessSyncCalls += 1
            test_outboundFreshnessScopeVisits += 1
        #endif
        let requirement = DomainDelegationScopeLinkConsent.ScopeFreshnessRequirement(
            scopeID: scopeID,
            observer: observer.sessionID,
            target: targetRequirement
        )
        let snapshot = scopeConsent.freshnessSnapshot(scopeRequirements: [requirement], at: date)
        if var existing = outboundFreshnessByObserver[observer],
           existing.consentRevision == snapshot.revision,
           existing.earliestExpiry.map({ $0 > date }) ?? true
        {
            if let candidate = snapshot.earliestExpiry,
               existing.earliestExpiry == nil || candidate < existing.earliestExpiry!
            {
                existing.earliestExpiry = candidate
                existing.earliestExpiryScopeID = snapshot.earliestExpiryScopeID
            }
            existing.allScopesConsented = existing.allScopesConsented && (snapshot.activeGrantCount == 1)
            outboundFreshnessByObserver[observer] = existing
            communicationReadiness.recordOutboundFreshness(
                for: observer,
                oldestConsentRevision: existing.consentRevision,
                earliestExpiry: existing.earliestExpiry
            )
            return (snapshot.allPermitsMultipleTargets, snapshot.revision)
        }
        if outboundFreshnessByObserver[observer] == nil,
           (outboundScopesByObserver[observer]?.count ?? 0) <= 1
        {
            let cache = ScopeFreshnessCache(
                consentRevision: snapshot.revision,
                earliestExpiry: snapshot.earliestExpiry,
                earliestExpiryScopeID: snapshot.earliestExpiryScopeID,
                allScopesConsented: snapshot.activeGrantCount == 1
            )
            outboundFreshnessByObserver[observer] = cache
            communicationReadiness.recordOutboundFreshness(
                for: observer,
                oldestConsentRevision: cache.consentRevision,
                earliestExpiry: cache.earliestExpiry
            )
            return (snapshot.allPermitsMultipleTargets, snapshot.revision)
        }
        syncOutboundFreshness(for: observer, at: date)
        return (snapshot.allPermitsMultipleTargets, snapshot.revision)
    }

    private func syncInboundFreshness(
        for target: DomainAgentSessionLinkEndpointIdentity,
        at sampledDate: Date? = nil
    ) {
        guard let scopeBuckets = inboundScopesByTarget[target], !scopeBuckets.isEmpty else {
            inboundFreshnessByTarget.removeValue(forKey: target)
            return
        }
        let date = sampledDate ?? now()
        let requirements = inboundScopeRequirements(for: target, buckets: scopeBuckets)
        let snapshot = scopeConsent?.freshnessSnapshot(scopeRequirements: requirements, at: date)
        inboundFreshnessByTarget[target] = ScopeFreshnessCache(
            consentRevision: snapshot?.revision ?? 0,
            earliestExpiry: snapshot?.earliestExpiry,
            earliestExpiryScopeID: snapshot?.earliestExpiryScopeID,
            allScopesConsented: (snapshot?.activeGrantCount ?? 0) == scopeBuckets.count
        )
    }

    private func insertInboundScopeFreshness(
        target: DomainAgentSessionLinkEndpointIdentity,
        scopeID: UUID,
        singleObserverSessionID: UUID?
    ) {
        let date = now()
        guard let scopeConsent else {
            syncInboundFreshness(for: target, at: date)
            return
        }
        let requirement = DomainDelegationScopeLinkConsent.ScopeFreshnessRequirement(
            scopeID: scopeID,
            observer: singleObserverSessionID,
            target: .single(target.sessionID)
        )
        let snapshot = scopeConsent.freshnessSnapshot(scopeRequirements: [requirement], at: date)
        if var existing = inboundFreshnessByTarget[target],
           existing.consentRevision == snapshot.revision,
           existing.earliestExpiry.map({ $0 > date }) ?? true
        {
            if let candidate = snapshot.earliestExpiry,
               existing.earliestExpiry == nil || candidate < existing.earliestExpiry!
            {
                existing.earliestExpiry = candidate
                existing.earliestExpiryScopeID = snapshot.earliestExpiryScopeID
            }
            existing.allScopesConsented = existing.allScopesConsented && (snapshot.activeGrantCount == 1)
            inboundFreshnessByTarget[target] = existing
            return
        }
        if inboundFreshnessByTarget[target] == nil,
           (inboundScopesByTarget[target]?.count ?? 0) <= 1
        {
            inboundFreshnessByTarget[target] = ScopeFreshnessCache(
                consentRevision: snapshot.revision,
                earliestExpiry: snapshot.earliestExpiry,
                earliestExpiryScopeID: snapshot.earliestExpiryScopeID,
                allScopesConsented: snapshot.activeGrantCount == 1
            )
            return
        }
        syncInboundFreshness(for: target, at: date)
    }

    @discardableResult
    private func advanceTargetLinkSetRevision(_ targetSessionID: UUID) -> UInt64 {
        let next = (targetLinkSetRevisions[targetSessionID] ?? 0) &+ 1
        targetLinkSetRevisions[targetSessionID] = next
        return next
    }

    // MARK: - Exact communication membership

    private func relationshipIDs(for id: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        for pair in communication.pairs[id] ?? [] {
            result.formUnion(communication.ids[pair] ?? [])
        }
        return result
    }

    /// UUID-wide safety cutoff, deliberately independent of visibility, consent,
    /// and orphan status. Exclude only the exact retiring generation.
    package func hasOtherRelationship(
        forSessionID id: UUID, excluding reference: DomainAgentSessionLinkReference? = nil
    ) -> Bool {
        relationshipIDs(for: id).contains { links[$0]?.grant.reference != reference }
    }

    package func hasLaneQualifyingLink(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        !isDraining && !isShutDown && activeDirectGrant(endpoint: endpoint, excludingOutboundTargets: []) != nil
    }

    /// Stored authority only; effective Full Access still requires the ordinary
    /// per-operation lease and commit authorization.
    package func hasManagementLink(
        observer: DomainAgentSessionLinkEndpointIdentity, target: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        !isDraining && !isShutDown && activeLink(observer: observer, target: target)?.grant.capabilities.contains(.manage) == true
    }

    /// The bridge supplies deltas from unique, freshly resolved, location-free
    /// candidates. Missing proof (including duplicate UUIDs) is an explicit nil.
    @discardableResult
    package func updateCommunicationEligibility(
        _ changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]
    ) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        applyCommunicationReadiness(communicationReadiness.sample(changes))
    }

    @discardableResult
    package func applyCommunicationReadiness(
        _ sample: DomainAgentSessionCommunicationReadiness.Sample
    ) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        guard !isDraining, !isShutDown, sample.owner === communicationReadiness else { return [] }
        let losses = communicationReadiness.withdrawals(for: sample)
        var changes: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
        var withdrawals: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
        for (id, endpoint) in sample.changes where sample.sequence > lastReadinessSample[id, default: 0] {
            lastReadinessSample[id] = sample.sequence
            if endpoint != nil, losses.contains(id) {
                withdrawals.updateValue(nil, forKey: id)
            }
            changes.updateValue(endpoint, forKey: id)
        }
        // Retire the old membership even when eligibility already recovered. Acknowledge
        // only after reconciliation revoked its fence and installed the latest sample.
        var touched = installCommunicationEligibility(withdrawals)
        touched.formUnion(installCommunicationEligibility(changes))
        if !losses.isEmpty {
            communicationReadiness.acknowledge(losses, through: sample)
        }
        return touched
    }

    private func installCommunicationEligibility(
        _ changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]
    ) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        var affected: Set<DomainAgentSessionLinkPairKey> = []
        var changed: Set<UUID> = []
        for (id, candidate) in changes {
            let next = candidate?.sessionID == id && candidate?.hasResolvedPersistentBinding == true ? candidate : nil
            guard communication.eligible[id] != next else { continue }
            communication.setEligible(next, for: id)
            changed.insert(id)
            affected.formUnion(communication.pairs[id] ?? [])
        }
        guard !changed.isEmpty else { return [] }
        for edit in pairReservations.values where changed.contains(edit.expected.key.lowID) || changed.contains(edit.expected.key.highID) {
            abandonPairEdit(edit)
        }
        return refreshCommunication(affected, communicationOnly: true)
    }

    /// Invoke after replacing the consent input and at the existing expiry boundary.
    /// Until then a stale scoped page is suppressed, never repaired by a read.
    @discardableResult
    package func refreshCommunicationConsent() -> Set<DomainAgentSessionLinkEndpointIdentity> {
        let date = now()
        var affectedObservers: Set<DomainAgentSessionLinkEndpointIdentity> = []
        for observer in outboundScopesByObserver.keys {
            let previous = outboundFreshnessByObserver[observer]
            // Sample `date` once and compare the prior cache directly against the actual
            // replacement cache so clock crossings or concurrent consent publications cannot
            // replace an elapsed/stale cache without advancing `observerLinkSetRevision`.
            let next = syncOutboundFreshness(for: observer, at: date)
            let changed = previous != next
                || (previous?.earliestExpiry.map { $0 <= date } ?? false)
            if changed {
                advanceObserverLinkSetRevision(observer.sessionID)
                affectedObservers.insert(observer)
            }
        }
        for target in inboundScopesByTarget.keys {
            syncInboundFreshness(for: target, at: date)
        }
        // Source consent also gates observation grants and their catalog surface.
        var touched = refreshCommunication(communication.scopedPairs, communicationOnly: false, at: date)
        let extraObservers = affectedObservers.subtracting(touched)
        if !extraObservers.isEmpty {
            publish(.init(
                kind: .targetStateChanged,
                authorityRevision: advanceAuthorityRevision(),
                affectedEndpoints: extraObservers,
                communicationOnly: false
            ))
            touched.formUnion(extraObservers)
        }
        return touched
    }

    private func refreshCommunication(
        _ pairs: Set<DomainAgentSessionLinkPairKey>,
        communicationOnly: Bool,
        at sampledDate: Date? = nil
    ) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        let touched = reconcile(pairs, committed: false, at: sampledDate)
        if !touched.isEmpty {
            publish(.init(
                kind: .targetStateChanged, authorityRevision: advanceAuthorityRevision(),
                affectedEndpoints: touched, communicationOnly: communicationOnly
            ))
        }
        return touched
    }

    private func reconcile(
        _ pairs: Set<DomainAgentSessionLinkPairKey>,
        committed: Bool,
        at sampledDate: Date? = nil
    ) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        let date = sampledDate ?? now()
        var touched: Set<DomainAgentSessionLinkEndpointIdentity> = []
        var freshnessChanges: Set<DomainAgentSessionLinkEndpointIdentity> = []
        var membershipChanges: [(DomainAgentSessionLinkPairKey, Int)] = []
        for pair in pairs {
            if committed, let edit = pairReservations[pair] {
                abandonPairEdit(edit)
            }
            let grants = (communication.ids[pair] ?? []).compactMap { links[$0]?.grant }
            communication.reconcile(
                pair, grants: grants, consent: scopeConsent, at: date,
                touched: &touched, freshnessChanges: &freshnessChanges, membershipChanges: &membershipChanges
            )
        }
        communication.finish(committed ? pairs : [], touched: touched, freshnessChanges: freshnessChanges)
        for endpoint in touched.union(freshnessChanges) {
            let freshness = communication.freshness(for: endpoint)
            communicationReadiness.recordCommunicationState(
                for: endpoint,
                revision: communication.revision(for: endpoint),
                oldestConsentRevision: freshness.oldestRevision,
                earliestExpiry: freshness.earliestExpiry
            )
        }
        communicationReadiness.updatePeers(membershipChanges, keys: communication.peerIDs(for:))
        return touched
    }

    package func communicationRevision(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> UInt64 {
        communication.revision(for: endpoint)
    }

    package func communicationActiveEndpoints() -> Set<DomainAgentSessionLinkEndpointIdentity> {
        guard !isDraining, !isShutDown else { return [] }
        return communication.activeEndpoints
    }

    #if DEBUG
        package var test_communicationPeerScanVisits: Int {
            communication.test_peerScanVisits
        }

        package var test_communicationScopedFreshnessVisits: Int {
            communication.test_scopedFreshnessScanVisits
        }

        package private(set) var test_outboundFreshnessSyncCalls = 0
        package private(set) var test_outboundFreshnessScopeVisits = 0
        package private(set) var test_membershipProofScopeVisits = 0
        package private(set) var test_catalogConsentIngressVisits = 0
        package private(set) var test_scopedLinkBucketNonUniqueMutations = 0
    #endif

    package typealias CommunicationEndpointSnapshot = DomainAgentSessionCommunicationEndpointSnapshot

    private func hasSuspendedCommunicationLinks(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard let pairKeys = communication.pairs[endpoint.sessionID], !pairKeys.isEmpty else {
            return false
        }
        for pair in pairKeys {
            let grants = (communication.ids[pair] ?? []).compactMap { links[$0]?.grant }
            let hasLiveStandardGrant = grants.contains {
                $0.level != nil
                    && ($0.observer == endpoint || $0.target == endpoint)
                    && hasSourceConsent($0)
            }
            if hasLiveStandardGrant {
                return true
            }
        }
        return false
    }

    package func communicationSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        limit: Int = 12,
        trackedPeerEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [],
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> CommunicationEndpointSnapshot {
        let rev = communication.revision(for: endpoint)
        let hasSuspended = hasSuspendedCommunicationLinks(for: endpoint)
        guard !isDraining, !isShutDown,
              let page = communicationPage(
                  for: endpoint,
                  offset: 0,
                  limit: limit,
                  excludingReferences: excludingReferences
              )
        else {
            return CommunicationEndpointSnapshot(
                revision: rev,
                page: nil,
                peers: [],
                isAvailable: false,
                hasSuspendedLinks: hasSuspended
            )
        }
        let tracked = communication.trackedPeers(
            for: endpoint,
            onlyEndpoints: trackedPeerEndpoints,
            consent: scopeConsent,
            at: now(),
            readiness: communicationReadiness,
            excludingReferences: excludingReferences
        )
        guard let tracked else {
            return CommunicationEndpointSnapshot(
                revision: rev,
                page: nil,
                peers: [],
                isAvailable: false,
                hasSuspendedLinks: hasSuspended
            )
        }
        return CommunicationEndpointSnapshot(
            revision: page.communicationRevision,
            page: page,
            peers: tracked.map {
                .init(
                    endpoint: $0.endpoint,
                    references: $0.references,
                    membershipGeneration: $0.membershipGeneration
                )
            },
            isAvailable: true,
            hasSuspendedLinks: page.eligiblePeerCount == 0 && hasSuspended
        )
    }

    package struct PromptInventoryInputs {
        package let outbound: DomainAgentSessionLinkInventory
        package let communication: CommunicationEndpointSnapshot
        package let hasFullOutboundManageSurface: Bool
        package let messagesPeers: [DomainAgentSessionLinkMessagesPeer]
        package let hasObservationOrNoticeProjection: Bool
    }

    /// Reads ONLY this exact endpoint's outbound links and bounded communication snapshot without
    /// scanning inbound targets or the full presentation catalog.
    package func promptInventoryInputs(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        communicationPageLimit: Int = 12,
        trackedPeerEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [],
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> PromptInventoryInputs {
        var items: [DomainAgentSessionLinkInventoryItem] = []
        var hasFullOutboundManageSurface = false
        for id in outboundLinksByEndpoint[endpoint] ?? [] {
            guard let record = links[id], record.grant.isObservation,
                  record.grant.observer == endpoint, hasSourceConsent(record.grant)
            else { continue }
            if record.grant.level == .manage {
                hasFullOutboundManageSurface = true
            }
            items.append(inventoryItem(record, outbound: true))
        }
        items.sort(by: Self.orderedByTarget)
        let outbound = DomainAgentSessionLinkInventory(
            sessionID: endpoint.sessionID,
            linkSetRevision: observerLinkSetRevisions[endpoint.sessionID] ?? 0,
            authorityRevision: authorityRevision,
            items: items
        )
        let comm = communicationSnapshot(
            for: endpoint,
            limit: communicationPageLimit,
            trackedPeerEndpoints: trackedPeerEndpoints,
            excludingReferences: excludingReferences
        )
        let hasObservationOrNoticeProjection = !items.isEmpty
            || targets[endpoint.sessionID] != nil
            || !(recentRevocationNotices[endpoint]?.isEmpty ?? true)
        return PromptInventoryInputs(
            outbound: outbound,
            communication: comm,
            hasFullOutboundManageSurface: hasFullOutboundManageSurface,
            messagesPeers: messagesPeers(for: endpoint),
            hasObservationOrNoticeProjection: hasObservationOrNoticeProjection
        )
    }

    package func communicationSnapshots(
        for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>,
        limit: Int = 12,
        trackedPeerEndpointsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<DomainAgentSessionLinkEndpointIdentity>] = [:],
        excludingReferencesBySessionID: [UUID: Set<DomainAgentSessionLinkReference>] = [:]
    ) -> [DomainAgentSessionLinkEndpointIdentity: CommunicationEndpointSnapshot] {
        var result: [DomainAgentSessionLinkEndpointIdentity: CommunicationEndpointSnapshot] = [:]
        result.reserveCapacity(endpoints.count)
        for endpoint in endpoints {
            result[endpoint] = communicationSnapshot(
                for: endpoint,
                limit: limit,
                trackedPeerEndpoints: trackedPeerEndpointsByEndpoint[endpoint] ?? [],
                excludingReferences: excludingReferencesBySessionID[endpoint.sessionID] ?? []
            )
        }
        return result
    }

    package func communicationPage(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        offset: Int = 0,
        limit: Int = 12,
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> DomainAgentSessionCommunicationPage? {
        guard !isDraining, !isShutDown, limit <= 100 else { return nil }
        return communication.page(
            endpoint,
            offset: offset,
            limit: limit,
            consent: scopeConsent,
            at: now(),
            readiness: communicationReadiness,
            excludingReferences: excludingReferences,
            grantLookup: excludingReferences.isEmpty ? nil : { [links] ref in
                guard let record = links[ref.linkID], record.grant.generation == ref.generation else { return nil }
                return record.grant
            }
        )
    }

    /// Returns one paged view of direct connections together with its synchronous response fence.
    package func communicationPageWithProof(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        offset: Int = 0,
        limit: Int = 12,
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> (page: DomainAgentSessionCommunicationPage, proof: DomainAgentSessionLinkPeerPageProof)? {
        guard let page = communicationPage(
            for: endpoint,
            offset: offset,
            limit: limit,
            excludingReferences: excludingReferences
        ) else { return nil }
        var membershipFences: [(pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)] = []
        var grantFences: [(linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)] = []
        var consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)] = []
        for peer in page.items {
            guard let pair = DomainAgentSessionLinkPairKey(endpoint.sessionID, peer.endpoint.sessionID),
                  let (resolvedPeer, references, _, membership) = communication.evidence(
                      sender: endpoint, pair: pair, destination: peer.endpoint.sessionID
                  ),
                  resolvedPeer == peer.endpoint
            else { return nil }
            let liveRefs = excludingReferences.isEmpty ? references : references.subtracting(excludingReferences)
            guard !liveRefs.isEmpty else { return nil }
            membershipFences.append((pair: pair, fence: membership))
            for reference in liveRefs {
                guard let record = activeRecord(for: reference), record.grant.level != nil else { return nil }
                grantFences.append((linkID: record.grant.id, fence: record.revocationFence))
                if let scopeID = record.grant.sourceScopeID {
                    consentChecks.append((
                        scopeID: scopeID,
                        observer: record.grant.observer.sessionID,
                        target: record.grant.target.sessionID
                    ))
                }
            }
        }
        let commFreshness = communication.freshness(for: endpoint)
        let proof = DomainAgentSessionLinkPeerPageProof(
            endpoint: endpoint,
            communicationRevision: page.communicationRevision,
            renderedPeerSessionIDs: page.items.map(\.endpoint.sessionID),
            readiness: communicationReadiness,
            membershipFences: membershipFences,
            grantFences: grantFences,
            consentChecks: consentChecks,
            pinnedCommunicationConsentRevision: commFreshness.oldestRevision,
            pinnedCommunicationEarliestExpiry: commFreshness.earliestExpiry,
            consent: scopeConsent,
            now: now
        )
        return (page, proof)
    }

    package func hasActiveCommunication(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> Bool {
        (communicationPage(for: endpoint, limit: 0, excludingReferences: excludingReferences)?.eligiblePeerCount ?? 0) > 0
    }

    package func communicationProof(
        sender: DomainAgentSessionLinkEndpointIdentity,
        destinationSessionID: UUID,
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> DomainAgentSessionCommunicationProof? {
        guard let key = DomainAgentSessionLinkPairKey(sender.sessionID, destinationSessionID),
              let (recipient, references, membershipGeneration, membership) = communication.evidence(
                  sender: sender, pair: key, destination: destinationSessionID
              ),
              communicationPage(for: sender, limit: 0) != nil,
              let recipientPage = communicationPage(for: recipient, limit: 0)
        else { return nil }
        let liveRefs = excludingReferences.isEmpty ? references : references.subtracting(excludingReferences)
        guard !liveRefs.isEmpty else { return nil }
        var records: [LinkRecord] = []
        for reference in liveRefs {
            guard let record = activeRecord(for: reference), record.grant.level != nil else { return nil }
            records.append(record)
        }
        let inverse = records.first { $0.grant.isObservation && $0.grant.observer == recipient }
        let pair = records.first { !$0.grant.isObservation }
        guard let selected = inverse ?? pair ?? records.first(where: { $0.grant.observer == sender }) else { return nil }
        return .init(
            sender: sender,
            recipient: recipient,
            direction: inverse != nil ? .recipient : pair != nil ? .pair : .sender,
            reference: selected.grant.reference,
            pairReferences: liveRefs,
            sourceScopeID: selected.grant.sourceScopeID,
            membershipGeneration: membershipGeneration,
            communicationRevision: recipientPage.communicationRevision,
            readiness: communicationReadiness,
            pairKey: key,
            membership: membership,
            fence: selected.revocationFence,
            consent: scopeConsent,
            now: now
        )
    }

    /// Re-proves an already-queued message's exact pinned communication evidence without
    /// substituting a newer generation, a successor membership generation, or an alternate direction.
    package func communicationProof(
        forReference reference: DomainAgentSessionLinkReference,
        direction: DomainAgentSessionCommunicationProof.Direction,
        membershipGeneration: UInt64? = nil,
        sender: DomainAgentSessionLinkEndpointIdentity,
        recipient: DomainAgentSessionLinkEndpointIdentity,
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> DomainAgentSessionCommunicationProof? {
        guard !isDraining, !isShutDown,
              !excludingReferences.contains(reference),
              let key = DomainAgentSessionLinkPairKey(sender.sessionID, recipient.sessionID),
              let (resolvedRecipient, references, currentMembershipGeneration, membership) = communication.evidence(
                  sender: sender, pair: key, destination: recipient.sessionID
              ),
              resolvedRecipient == recipient,
              membershipGeneration == nil || currentMembershipGeneration == membershipGeneration,
              references.contains(reference),
              communicationPage(for: sender, limit: 0) != nil,
              let recipientPage = communicationPage(for: recipient, limit: 0),
              let record = activeRecord(for: reference),
              record.grant.level != nil
        else { return nil }
        let matchesDirection: Bool = switch direction {
        case .recipient:
            record.grant.isObservation && record.grant.observer == recipient && record.grant.target == sender
        case .pair:
            !record.grant.isObservation && record.grant.pair == key
                && (
                    (record.grant.observer == sender && record.grant.target == recipient)
                        || (record.grant.observer == recipient && record.grant.target == sender)
                )
        case .sender:
            record.grant.isObservation && record.grant.observer == sender && record.grant.target == recipient
        }
        guard matchesDirection else { return nil }
        let liveRefs = excludingReferences.isEmpty ? references : references.subtracting(excludingReferences)
        return .init(
            sender: sender,
            recipient: recipient,
            direction: direction,
            reference: reference,
            pairReferences: liveRefs,
            sourceScopeID: record.grant.sourceScopeID,
            membershipGeneration: currentMembershipGeneration,
            communicationRevision: recipientPage.communicationRevision,
            readiness: communicationReadiness,
            pairKey: key,
            membership: membership,
            fence: record.revocationFence,
            consent: scopeConsent,
            now: now
        )
    }

    /// Captures synchronous handoff fences for a rendered membership inventory (both outbound
    /// oversight and communication connections, including zero-row budget-constrained inventories).
    package func membershipProof(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        outboundLinkSetRevision: UInt64? = nil,
        communicationRevision: UInt64,
        requiresOutbound: Bool = false,
        requiresConnections: Bool? = nil,
        renderedPeerSessionIDs: [UUID],
        renderedOutboundReferences: [DomainAgentSessionLinkReference] = [],
        excludingReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> DomainAgentSessionLinkMembershipProof? {
        guard !isDraining, !isShutDown else { return nil }
        let checksOutbound = outboundLinkSetRevision != nil
        let expectedOutbound = outboundLinkSetRevision ?? (observerLinkSetRevisions[endpoint.sessionID] ?? 0)
        if checksOutbound, (observerLinkSetRevisions[endpoint.sessionID] ?? 0) != expectedOutbound {
            return nil
        }
        let needsConnections = requiresConnections ?? !renderedPeerSessionIDs.isEmpty
        if needsConnections {
            guard let page = communicationPage(for: endpoint, limit: 0, excludingReferences: excludingReferences),
                  page.communicationRevision == communicationRevision,
                  page.eligiblePeerCount > 0
            else { return nil }
        } else if communication.revision(for: endpoint) != communicationRevision {
            return nil
        }
        var membershipFences: [(pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)] = []
        var grantFences: [(linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)] = []
        var consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)] = []
        for peerID in renderedPeerSessionIDs {
            guard let pair = DomainAgentSessionLinkPairKey(endpoint.sessionID, peerID),
                  let (_, references, _, membership) = communication.evidence(sender: endpoint, pair: pair, destination: peerID)
            else { return nil }
            let liveRefs = excludingReferences.isEmpty ? references : references.subtracting(excludingReferences)
            guard !liveRefs.isEmpty else { return nil }
            membershipFences.append((pair: pair, fence: membership))
            for reference in liveRefs {
                guard let record = activeRecord(for: reference), record.grant.level != nil else { return nil }
                grantFences.append((linkID: record.grant.id, fence: record.revocationFence))
                if let scopeID = record.grant.sourceScopeID {
                    consentChecks.append((
                        scopeID: scopeID,
                        observer: record.grant.observer.sessionID,
                        target: record.grant.target.sessionID
                    ))
                }
            }
        }
        var pinnedOutboundConsentRevision: UInt64?
        var pinnedOutboundEarliestExpiry: Date?
        if requiresOutbound {
            let proofDate = now()
            let scopeBuckets = outboundScopesByObserver[endpoint]
            let cachedOutboundFreshness: ScopeFreshnessCache?
            // Pin cached outbound scope consent revision + earliest expiry in O(1) directly in the
            // proof and reject stale/expired consent immediately without scanning scopes.
            if let scopeBuckets, !scopeBuckets.isEmpty {
                let currentRevision = scopeConsent?.publicationRevision ?? 0
                guard let cached = outboundFreshnessByObserver[endpoint],
                      cached.consentRevision == currentRevision,
                      cached.earliestExpiry.map({ $0 > proofDate }) ?? true
                else { return nil }
                cachedOutboundFreshness = cached
                pinnedOutboundConsentRevision = cached.consentRevision
                pinnedOutboundEarliestExpiry = cached.earliestExpiry
            } else {
                cachedOutboundFreshness = nil
            }
            if renderedOutboundReferences.isEmpty {
                let liveOutboundIDs = outboundLinksByEndpoint[endpoint] ?? []
                let allLiveOutboundConsented = (scopeBuckets?.isEmpty ?? true)
                    || (cachedOutboundFreshness?.allScopesConsented == true)
                if allLiveOutboundConsented, liveOutboundIDs.count > excludingReferences.count {
                    // O(1): every live outbound grant is consented and at least one cannot be excluded.
                } else {
                    var hasAnyConsentedOutbound = false
                    for id in liveOutboundIDs {
                        #if DEBUG
                            test_membershipProofScopeVisits += 1
                        #endif
                        if let record = links[id], record.grant.isObservation,
                           record.grant.observer == endpoint, hasSourceConsent(record.grant),
                           !excludingReferences.contains(record.grant.reference)
                        {
                            hasAnyConsentedOutbound = true
                            break
                        }
                    }
                    guard hasAnyConsentedOutbound else { return nil }
                }
            } else {
                for reference in renderedOutboundReferences {
                    guard !excludingReferences.contains(reference),
                          let record = activeRecord(for: reference),
                          record.grant.isObservation,
                          record.grant.observer == endpoint,
                          hasSourceConsent(record.grant)
                    else { return nil }
                    grantFences.append((linkID: record.grant.id, fence: record.revocationFence))
                    if let scopeID = record.grant.sourceScopeID {
                        #if DEBUG
                            test_membershipProofScopeVisits += 1
                        #endif
                        consentChecks.append((
                            scopeID: scopeID,
                            observer: record.grant.observer.sessionID,
                            target: record.grant.target.sessionID
                        ))
                    }
                }
            }
        }
        let commFreshness: (oldestRevision: UInt64?, earliestExpiry: Date?) = needsConnections
            ? communication.freshness(for: endpoint)
            : (oldestRevision: nil, earliestExpiry: nil)
        return DomainAgentSessionLinkMembershipProof(
            endpoint: endpoint,
            communicationRevision: communicationRevision,
            outboundLinkSetRevision: expectedOutbound,
            checksOutboundRevision: checksOutbound,
            requiresConnections: needsConnections,
            requiresOutbound: requiresOutbound,
            renderedPeerSessionIDs: renderedPeerSessionIDs,
            renderedOutboundReferences: renderedOutboundReferences,
            readiness: communicationReadiness,
            membershipFences: membershipFences,
            grantFences: grantFences,
            consentChecks: consentChecks,
            pinnedOutboundConsentRevision: pinnedOutboundConsentRevision,
            pinnedOutboundEarliestExpiry: pinnedOutboundEarliestExpiry,
            pinnedCommunicationConsentRevision: commFreshness.oldestRevision,
            pinnedCommunicationEarliestExpiry: commFreshness.earliestExpiry,
            consent: scopeConsent,
            now: now
        )
    }

    package struct CatalogSurfaceSnapshot: Equatable {
        package let outboundLinkSetRevision: UInt64
        package let inboundLinkSetRevision: UInt64
        package let communicationRevision: UInt64
        package let hasObservationLink: Bool
        package let hasActiveCommunication: Bool
        package let hasActiveOutboundLink: Bool
        package let derivedSurface: AgentSessionLinkToolSurface?

        package var hasAnyActiveLink: Bool {
            hasObservationLink || hasActiveCommunication
        }
    }

    /// Atomically samples revisions, live route flags, and the truthful derived catalog surface in
    /// one actor turn. Empty active routes yield `derivedSurface == nil` (fail-closed, never `.full`).
    package func catalogSurfaceSnapshot(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> CatalogSurfaceSnapshot {
        let outboundRevision = observerLinkSetRevisions[endpoint.sessionID] ?? 0
        let inboundRevision = targetLinkSetRevisions[endpoint.sessionID] ?? 0
        let commRevision = communication.revision(for: endpoint)
        guard !isDraining, !isShutDown else {
            return CatalogSurfaceSnapshot(
                outboundLinkSetRevision: outboundRevision,
                inboundLinkSetRevision: inboundRevision,
                communicationRevision: commRevision,
                hasObservationLink: false,
                hasActiveCommunication: false,
                hasActiveOutboundLink: false,
                derivedSurface: nil
            )
        }
        var routes: AgentSessionLinkToolSurface.Routes = []
        var hasActiveOutbound = false
        for id in outboundLinksByEndpoint[endpoint] ?? [] {
            guard let record = links[id], record.grant.observer == endpoint, hasSourceConsent(record.grant) else { continue }
            hasActiveOutbound = true
            switch record.grant.level {
            case .observe:
                routes.insert(.outboundObserve)
            case .manage:
                routes.insert(.full)
            case .messages:
                routes.insert(.peerCommunication)
            case nil:
                routes.insert(.outboundRestricted)
            }
        }
        var hasInboundObservation = false
        if let target = targets[endpoint.sessionID], target.endpoint == endpoint {
            for id in target.inboundLinkIDs {
                guard let record = links[id], record.grant.target == endpoint, hasSourceConsent(record.grant) else { continue }
                hasInboundObservation = true
                routes.insert(.inboundObservation)
                if record.grant.qualifiesForLane {
                    routes.insert(.laneCreation)
                }
            }
        }
        let hasActiveComm = hasActiveCommunication(endpoint: endpoint)
        if hasActiveComm {
            routes.insert(.peerCommunication)
        }
        return CatalogSurfaceSnapshot(
            outboundLinkSetRevision: outboundRevision,
            inboundLinkSetRevision: inboundRevision,
            communicationRevision: commRevision,
            hasObservationLink: hasActiveOutbound || hasInboundObservation,
            hasActiveCommunication: hasActiveComm,
            hasActiveOutboundLink: hasActiveOutbound,
            derivedSurface: AgentSessionLinkToolSurface(activeRoutes: routes)
        )
    }

    /// Derives the truthful `agent_session_link` catalog surface from the caller's exact live routes.
    /// Returns `nil` when no live route exists (never promoting empty routes to `.full`).
    package func agentSessionLinkToolSurface(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkToolSurface? {
        catalogSurfaceSnapshot(for: endpoint).derivedSurface
    }

    // MARK: - Three-slot live edits

    /// Snapshot all three exact slots, including absence. A duplicate incarnation
    /// blocks editing rather than being mistaken for an absent direction.
    package func pairState(
        between first: DomainAgentSessionLinkEndpointIdentity, and second: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkPairState? {
        guard !isDraining, !isShutDown, first.hasResolvedPersistentBinding, second.hasResolvedPersistentBinding,
              let key = DomainAgentSessionLinkPairKey(first.sessionID, second.sessionID) else { return nil }
        var grants: [DomainAgentSessionLinkKey: DomainAgentSessionLinkGrant] = [:]
        for id in communication.ids[key] ?? [] {
            guard let grant = links[id]?.grant,
                  (grant.observer == first && grant.target == second) || (grant.observer == second && grant.target == first),
                  grants.updateValue(grant, forKey: grant.key) == nil else { return nil }
        }
        return .init(
            key: key, first: first, second: second, epoch: communication.epochs[key] ?? 0, runtimeID: runtimeID,
            firstEligibilityEpoch: communication.eligibilityEpochs[first.sessionID] ?? 0,
            secondEligibilityEpoch: communication.eligibilityEpochs[second.sessionID] ?? 0, grants: grants
        )
    }

    private func canEdit(_ state: DomainAgentSessionLinkPairState) -> Bool {
        communicationReadiness.permitsPair(state.first.sessionID, state.second.sessionID)
            && communication.eligible[state.first.sessionID] == state.first && communication.eligible[state.second.sessionID] == state.second
            && state.grants.values.allSatisfy { hasSourceConsent($0) }
    }

    /// The host separately captures the durable three-slot assertion before
    /// suspension and rechecks it before commit. No reservation grants access.
    package func reservePairEdit(
        expected: DomainAgentSessionLinkPairState, edit: DomainAgentSessionLinkPairEdit
    ) throws -> DomainAgentSessionLinkPairReservation {
        guard pairState(between: expected.first, and: expected.second) == expected else { throw DomainAgentSessionLinkPairError.stale }
        let key = expected.key
        let (changes, removals) = try expected.changes(for: edit)
        if case .unlink = edit {
            cancelPendingEdits(for: [key])
        } else {
            guard canEdit(expected) else { throw DomainAgentSessionLinkPairError.unavailable }
            // A reduction can preempt unfinished additions; the interrupted edit's
            // later commit/abandon cannot consume this reservation.
            let reduces = expected.grants.values.contains { grant in
                guard grant.isObservation, removals.contains(grant.reference) else { return false }
                return !changes.contains { $0.holder == grant.observer && $0.level == .manage }
            }
            if reduces {
                cancelPendingEdits(for: [key])
            }
            guard pairReservations[key] == nil, !pendingReservations.values.contains(where: {
                DomainAgentSessionLinkPairKey($0.observer.sessionID, $0.target.sessionID) == key
            }) else { throw DomainAgentSessionLinkPairError.pending }
        }
        let editID = UUID()
        let revision = advanceAuthorityRevision()
        var additions: [DomainAgentSessionLinkPendingReservation] = []
        for (holder, subject, level) in changes {
            let pending = DomainAgentSessionLinkPendingReservation(
                linkID: UUID(), generation: nextLinkGeneration, observer: holder, target: subject,
                capabilities: level.capabilities, requiresExistingOutboundLink: false,
                provisionallyInstallsTargetObservation: level != .messages && targets[subject.sessionID] == nil,
                reservedAtAuthorityRevision: revision, level: level, pairEditID: editID
            )
            nextLinkGeneration &+= 1
            pendingReservations[pending.linkID] = pending
            additions.append(pending)
        }
        let reservation = DomainAgentSessionLinkPairReservation(
            id: editID, revision: revision, expected: expected, additions: additions, removals: removals
        )
        pairReservations[key] = reservation
        return reservation
    }

    /// Single-hop path for withdrawal and pre-seeded reductions, before any
    /// asynchronous cleanup. Seeds are keyed by exact subject, not just UUID.
    package func applyPairEdit(
        expected: DomainAgentSessionLinkPairState, edit: DomainAgentSessionLinkPairEdit,
        seedsByTarget: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionLinkObservationSeed] = [:]
    ) throws -> DomainAgentSessionLinkPairCommit {
        let reservation = try reservePairEdit(expected: expected, edit: edit)
        var seeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
        for addition in reservation.additions where addition.level != .messages {
            seeds[addition.linkID] = seedsByTarget[addition.target]
        }
        return try commitPairEdit(reservation, seeds: seeds)
    }

    package func abandonPairEdit(_ edit: DomainAgentSessionLinkPairReservation) {
        guard pairReservations[edit.expected.key]?.id == edit.id else { return }
        pairReservations[edit.expected.key] = nil
        for pending in edit.additions {
            pendingReservations[pending.linkID] = nil
        }
    }

    private func cancelPendingEdits(for keys: Set<DomainAgentSessionLinkPairKey>) {
        for key in keys {
            if let pending = pairReservations[key] {
                abandonPairEdit(pending)
            }
        }
        pendingReservations = pendingReservations.filter { _, pending in
            guard let key = DomainAgentSessionLinkPairKey(pending.observer.sessionID, pending.target.sessionID) else { return false }
            return !keys.contains(key)
        }
    }

    /// Pass precisely one seed per new observation, keyed by reserved link ID.
    /// Replacements revoke the old fence before exposing any successor. No await,
    /// disk access, intermediate publication or fallible step after validation.
    package func commitPairEdit(
        _ edit: DomainAgentSessionLinkPairReservation, seeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
    ) throws -> DomainAgentSessionLinkPairCommit {
        let state = edit.expected
        guard pairReservations[state.key] == edit else { throw DomainAgentSessionLinkPairError.stale }
        defer { abandonPairEdit(edit) }
        guard pairState(between: state.first, and: state.second) == state,
              edit.additions.allSatisfy({ pendingReservations[$0.linkID] == $0 }) else { throw DomainAgentSessionLinkPairError.stale }
        let unlink = edit.additions.isEmpty && edit.removals.count == state.grants.count
        guard unlink || canEdit(state) else { throw DomainAgentSessionLinkPairError.unavailable }
        let observations = edit.additions.filter { $0.level != .messages }
        guard seeds.count == observations.count else { throw DomainAgentSessionLinkPairError.invalidSeed }
        for pending in observations {
            guard let seed = seeds[pending.linkID], seed.endpoint == pending.target, seed.snapshot.sessionID == pending.target.sessionID,
                  targets[pending.target.sessionID].map({ $0.endpoint == pending.target }) ?? true else { throw DomainAgentSessionLinkPairError.invalidSeed }
        }
        if edit.additions.isEmpty, edit.removals.isEmpty {
            return .init(state: state, activations: [], revocations: [])
        }
        let revision = advanceAuthorityRevision()
        let removed = state.grants.values.filter { edit.removals.contains($0.reference) }
        let notices = detach(Set(removed.map(\.id)), reason: .userRequested)
        let inserted = edit.additions.map { insert($0, seed: seeds[$0.linkID], revision: revision) }
        let changed = (removed + inserted.map(\.0)).filter(\.isObservation)
        for id in Set(changed.map(\.observer.sessionID)) {
            advanceObserverLinkSetRevision(id)
        }
        for id in Set(changed.map(\.target.sessionID)) {
            advanceTargetLinkSetRevision(id)
        }
        let affected = reconcile([state.key], committed: true).union([state.first, state.second])
        let activations = inserted.compactMap { grant, installs -> DomainAgentSessionLinkActivation? in
            guard grant.isObservation else { return nil }
            return .init(grant: grant, installsTargetObservation: installs, observerInventory: links(forObserverEndpoint: grant.observer))
        }
        publish(.init(
            kind: inserted.isEmpty ? .revoked : .activated, authorityRevision: revision,
            affectedEndpoints: affected, communicationOnly: changed.isEmpty
        ))
        // The validated exact slots were the only records changed in this actor turn.
        let result = pairState(between: state.first, and: state.second)!
        return .init(state: result, activations: activations, revocations: notices)
    }

    // MARK: - Reservation and activation

    /// Reserves a pending directed link, or returns the existing active link for the same endpoint
    /// pair. Reservation alone grants nothing: the bridge must activate with a seeded snapshot.
    package func reserveLink(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        capabilities: Set<DomainAgentSessionLinkCapability> = DomainAgentSessionLinkCapability.managed,
        requiresExistingOutboundLink: Bool = false,
        requiresExistingDirectLink: Bool = false,
        sourceScopeID: UUID? = nil
    ) -> DomainAgentSessionLinkReservationDisposition {
        guard !isDraining, !isShutDown else { return .rejected(.shuttingDown) }
        guard observer.sessionID != target.sessionID, observer != target else {
            return .rejected(.selfMonitor)
        }
        guard observer.hasResolvedPersistentBinding else { return .rejected(.observerBindingUnresolved) }
        guard target.hasResolvedPersistentBinding else { return .rejected(.targetBindingUnresolved) }

        guard hasSourceConsent(scopeID: sourceScopeID, observer: observer.sessionID, target: target.sessionID) else {
            return .rejected(.sourceScopeUnavailable)
        }
        guard !requiresExistingDirectLink || hasLaneQualifyingLink(endpoint: observer) else {
            return .rejected(.observerHasNoActiveLink)
        }
        if let existing = activeLink(observer: observer, target: target) {
            return .existing(existing.grant)
        }
        guard let key = DomainAgentSessionLinkPairKey(observer.sessionID, target.sessionID),
              pairReservations[key] == nil else { return .rejected(.reservationAlreadyPending) }
        // A scoped or legacy Add may reuse an existing direction but may never
        // overwrite expired evidence pending cleanup or create a mixed pair.
        let standard = capabilities == DomainAgentSessionLinkCapability.managed
        for id in communication.ids[key] ?? [] {
            guard let grant = links[id]?.grant else { continue }
            if grant.isObservation, grant.observer == observer, grant.target == target {
                return .rejected(.sourceScopeUnavailable)
            }
            if (grant.level != nil) != standard {
                return .rejected(.reservationAlreadyPending)
            }
        }
        guard !requiresExistingOutboundLink || hasActiveOutboundLink(observerEndpoint: observer) else {
            return .rejected(.observerHasNoActiveOutboundLink)
        }
        if pendingReservations.values.contains(where: { $0.level != .messages && $0.observer == observer && $0.target == target }) {
            return .rejected(.reservationAlreadyPending)
        }

        // A target record bound to a different incarnation is stale by construction. Fail its links
        // closed before admitting a new one rather than mixing incarnations under one session ID.
        //
        // The resulting notices ride out on the disposition: they revoke links belonging to observers
        // that are not party to this call, and the change feed alone can drop the event that would
        // have repaired them.
        var collateralRevocations: [DomainAgentSessionLinkRevocationNotice] = []
        if let existingTarget = targets[target.sessionID], existingTarget.endpoint != target {
            collateralRevocations = revokeLinks(
                withIDs: existingTarget.inboundLinkIDs,
                reason: .targetIdentityDrift
            )
            targets.removeValue(forKey: target.sessionID)
        }

        // A pending reservation already claims the first-inbound role for this target, so a second
        // concurrent observer must not also be told to install an observation/publication chain.
        let hasPendingInboundReservation = pendingReservations.values.contains {
            $0.level != .messages && $0.target.sessionID == target.sessionID
        }
        let reservation = DomainAgentSessionLinkPendingReservation(
            linkID: UUID(),
            generation: nextLinkGeneration,
            observer: observer,
            target: target,
            capabilities: capabilities,
            requiresExistingOutboundLink: requiresExistingOutboundLink,
            requiresExistingDirectLink: requiresExistingDirectLink,
            provisionallyInstallsTargetObservation: targets[target.sessionID] == nil
                && !hasPendingInboundReservation,
            reservedAtAuthorityRevision: advanceAuthorityRevision(),
            sourceScopeID: sourceScopeID
        )
        nextLinkGeneration &+= 1
        pendingReservations[reservation.linkID] = reservation
        return .reserved(reservation, collateralRevocations: collateralRevocations)
    }

    /// Activates a pending reservation with its synchronously built seed snapshot, so `poll` can
    /// never race an uninitialized active link.
    package func activateLink(
        reservation: DomainAgentSessionLinkPendingReservation,
        initialSnapshot: DomainAgentSessionObservationSnapshot,
        sourcePublicationSequence: UInt64,
        runFacts: AgentRunQuietFacts? = nil
    ) -> DomainAgentSessionLinkActivationDisposition {
        guard !isDraining, !isShutDown else {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.shuttingDown)
        }
        guard reservation.pairEditID == nil, let pending = pendingReservations[reservation.linkID], pending == reservation else {
            return .rejected(.unknownReservation)
        }
        guard hasSourceConsent(scopeID: reservation.sourceScopeID, observer: reservation.observer.sessionID, target: reservation.target.sessionID) else {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.sourceScopeUnavailable)
        }
        guard initialSnapshot.sessionID == reservation.target.sessionID else {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.snapshotSessionMismatch)
        }
        if let existingTarget = targets[reservation.target.sessionID],
           existingTarget.endpoint != reservation.target
        {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.endpointDrift)
        }
        let pair = DomainAgentSessionLinkPairKey(reservation.observer.sessionID, reservation.target.sessionID)
        let mixed = pair.flatMap { communication.ids[$0] }?.contains { id in
            guard let grant = links[id]?.grant else { return false }
            return (grant.level == nil) != (reservation.level == nil)
        } ?? false
        if mixed || activeLink(observer: reservation.observer, target: reservation.target) != nil {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.endpointDrift)
        }
        if reservation.requiresExistingOutboundLink,
           !hasActiveOutboundLink(observerEndpoint: reservation.observer)
        {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.observerHasNoActiveOutboundLink)
        }
        if reservation.requiresExistingDirectLink,
           !hasLaneQualifyingLink(endpoint: reservation.observer)
        {
            pendingReservations.removeValue(forKey: reservation.linkID)
            return .rejected(.observerHasNoActiveLink)
        }

        pendingReservations.removeValue(forKey: reservation.linkID)
        let revision = advanceAuthorityRevision()
        let (grant, installs) = insert(reservation, seed: .init(
            endpoint: reservation.target, snapshot: initialSnapshot,
            sourcePublicationSequence: sourcePublicationSequence, runFacts: runFacts
        ), revision: revision)
        let linkSetRevision = advanceObserverLinkSetRevision(grant.observer.sessionID)
        advanceTargetLinkSetRevision(grant.target.sessionID)
        let affected = reconcile([grant.pair], committed: true).union([grant.observer, grant.target])
        publish(DomainAgentSessionLinkChangeEvent(
            kind: .activated, authorityRevision: revision, linkID: grant.id, linkGeneration: grant.generation,
            observerSessionID: grant.observer.sessionID, targetSessionID: grant.target.sessionID,
            observerLinkSetRevision: linkSetRevision, affectedEndpoints: affected
        ))
        return .activated(.init(grant: grant, installsTargetObservation: installs, observerInventory: links(forObserverEndpoint: grant.observer)))
    }

    /// Called only after validating every seed in the transaction. No failure or
    /// publication between the first removal and the last installation.
    private func insert(
        _ reservation: DomainAgentSessionLinkPendingReservation,
        seed: DomainAgentSessionLinkObservationSeed?, revision: UInt64
    ) -> (DomainAgentSessionLinkGrant, Bool) {
        let grant = DomainAgentSessionLinkGrant(
            id: reservation.linkID,
            generation: reservation.generation,
            observer: reservation.observer,
            target: reservation.target,
            createdAt: now(),
            capabilities: reservation.capabilities,
            sourceScopeID: reservation.sourceScopeID,
            level: reservation.level
        )
        links[grant.id] = LinkRecord(grant: grant, activationAuthorityRevision: revision)
        communication.insert(grant)
        guard grant.isObservation, let seed else { return (grant, false) }
        activeObservers.insert(grant.observer)
        authorizationLinks[AuthorizationKey(observer: grant.observer, targetSessionID: grant.target.sessionID), default: []].insert(grant.id)
        outboundLinksByEndpoint[grant.observer, default: []].insert(grant.id)
        if let scopeID = grant.sourceScopeID {
            let change = outboundScopesByObserver[grant.observer, default: [:]][scopeID, default: ScopedLinkBucket()]
                .insert(peerSessionID: grant.target.sessionID)
            #if DEBUG
                if change.wasNonUnique {
                    test_scopedLinkBucketNonUniqueMutations += 1
                }
            #endif
            let currentConsentRev = scopeConsent?.publicationRevision ?? 0
            let needsOutboundInsertSync = change.wasEmpty
                || (change.becameMultiple && !(change.cachedPermitsMultipleTargets && change.cachedConsentRevision == currentConsentRev))
            if needsOutboundInsertSync {
                let meta = insertOutboundScopeFreshness(
                    observer: grant.observer,
                    scopeID: scopeID,
                    targetRequirement: change.targetRequirement
                )
                outboundScopesByObserver[grant.observer]?[scopeID]?.cachedPermitsMultipleTargets = meta.permitsMultipleTargets
                outboundScopesByObserver[grant.observer]?[scopeID]?.cachedConsentRevision = meta.consentRevision
            }
            let targetChange = inboundScopesByTarget[grant.target, default: [:]][scopeID, default: ScopedLinkBucket()]
                .insert(peerSessionID: grant.observer.sessionID)
            #if DEBUG
                if targetChange.wasNonUnique {
                    test_scopedLinkBucketNonUniqueMutations += 1
                }
            #endif
            if targetChange.wasEmpty || targetChange.becameMultiple {
                insertInboundScopeFreshness(
                    target: grant.target,
                    scopeID: scopeID,
                    singleObserverSessionID: targetChange.singlePeerSessionID
                )
            }
        }

        // The installer role belongs to the activation that actually creates the target record, not
        // to whichever reservation was provisionally elected. An elected reservation can be abandoned
        // or lifecycle-invalidated while a sibling survives, and that sibling must then install the
        // observation instead of activating into a target that nobody is publishing for.
        let installsTargetObservation = targets[reservation.target.sessionID] == nil
        if var existingTarget = targets[reservation.target.sessionID] {
            // Joining an existing record: this caller does not own the publication chain, so its
            // `sourcePublicationSequence` is meaningless here and must never move the high-water mark
            // that fences the installing chain.
            existingTarget.inboundLinkIDs.insert(grant.id)
            targets[reservation.target.sessionID] = existingTarget
        } else {
            let sequence = allocateChangeSequence(for: reservation.target.sessionID)
            targets[reservation.target.sessionID] = TargetRecord(
                endpoint: reservation.target,
                snapshot: canonicalSnapshot(seed.snapshot, previous: nil),
                runFacts: seed.runFacts,
                changeSequence: sequence,
                // Seeded only from the chain that is actually installing.
                sourcePublicationHighWater: seed.sourcePublicationSequence,
                inboundLinkIDs: [grant.id]
            )
        }

        return (grant, installsTargetObservation)
    }

    /// Rolls back a reservation whose seeding failed or whose endpoints drifted before activation.
    package func abandonReservation(_ reservation: DomainAgentSessionLinkPendingReservation) {
        guard reservation.pairEditID == nil, pendingReservations[reservation.linkID] == reservation else { return }
        pendingReservations.removeValue(forKey: reservation.linkID)
    }

    private func allocateChangeSequence(for sessionID: UUID) -> UInt64 {
        let sequence = nextChangeSequenceBySession[sessionID] ?? 1
        nextChangeSequenceBySession[sessionID] = sequence &+ 1
        return sequence
    }

    private func activeLink(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> LinkRecord? {
        let key = AuthorizationKey(observer: observer, targetSessionID: target.sessionID)
        for id in authorizationLinks[key] ?? [] {
            if let record = links[id], record.grant.target == target, hasSourceConsent(record.grant) {
                return record
            }
        }
        return nil
    }

    /// Returns the active grant recorded for one exact link generation.
    ///
    /// This is a read-only authority lookup for callers that already hold a generation-qualified
    /// reference. It neither resolves live endpoints nor mints a lease, and a stale generation can
    /// never observe the grant that replaced it.
    package func activeGrant(
        for reference: DomainAgentSessionLinkReference
    ) -> DomainAgentSessionLinkGrant? {
        activeRecord(for: reference)?.grant
    }

    private func activeRecord(for reference: DomainAgentSessionLinkReference) -> LinkRecord? {
        guard let record = links[reference.linkID],
              record.grant.generation == reference.generation, hasSourceConsent(record.grant)
        else { return nil }
        return record
    }

    /// Pin the issuing record, not the observer's entire inventory. A relink has a new fence.
    package func overseerMessageWithdrawal(
        observer: DomainAgentSessionLinkEndpointIdentity,
        reference: DomainAgentSessionLinkReference,
        source: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainOverseerMessageWithdrawal? {
        guard !isDraining, !isShutDown, let record = activeRecord(for: reference),
              record.grant.isObservation, record.grant.observer == observer, record.grant.target == source else { return nil }
        return DomainOverseerMessageWithdrawal(
            grant: record.grant, fence: record.revocationFence, consent: scopeConsent, now: now
        )
    }

    // MARK: - Inventory

    /// Inventory for one exact observer incarnation.
    ///
    /// A session UUID can be live in more than one window at once, and the app models that
    /// explicitly. Scoping by UUID would hand a duplicate incarnation the grants of the incarnation
    /// the user actually authorized, so every authorization-bearing inventory read takes an endpoint.
    package func links(
        forObserverEndpoint observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkInventory {
        inventory(
            forObserver: observerEndpoint.sessionID,
            matching: { $0.grant.observer == observerEndpoint }
        )
    }

    /// Inventory for every incarnation of one observer session UUID.
    ///
    /// Only for UUID-scoped bookkeeping — lifecycle sweeps, pruning, and revocation — never for
    /// authorizing or publishing to a caller.
    package func links(forObserver observerSessionID: UUID) -> DomainAgentSessionLinkInventory {
        inventory(
            forObserver: observerSessionID,
            matching: { $0.grant.observer.sessionID == observerSessionID }
        )
    }

    /// Cap accounting is UUID-scoped, unlike caller authorization. Keep the grant's exact target
    /// incarnation so a second live binding with the same session UUID cannot hide its slot.
    package func linkedTargetEndpoints(
        forObserverSessionID sessionID: UUID
    ) -> (endpoints: [DomainAgentSessionLinkEndpointIdentity], authorityRevision: UInt64) {
        let endpoints = relationshipIDs(for: sessionID).compactMap { id -> DomainAgentSessionLinkEndpointIdentity? in
            guard let grant = links[id]?.grant, grant.isObservation, grant.observer.sessionID == sessionID else { return nil }
            return grant.target
        }
        return (endpoints, authorityRevision)
    }

    private func inventory(
        forObserver observerSessionID: UUID,
        matching predicate: (LinkRecord) -> Bool
    ) -> DomainAgentSessionLinkInventory {
        var items: [DomainAgentSessionLinkInventoryItem] = []
        for id in relationshipIDs(for: observerSessionID) {
            guard let record = links[id], record.grant.isObservation, predicate(record), hasSourceConsent(record.grant) else { continue }
            items.append(inventoryItem(record, outbound: true))
        }
        items.sort(by: Self.orderedByTarget)
        return DomainAgentSessionLinkInventory(
            sessionID: observerSessionID,
            linkSetRevision: observerLinkSetRevisions[observerSessionID] ?? 0,
            authorityRevision: authorityRevision,
            items: items
        )
    }

    /// Inbound inventory for one exact target incarnation.
    package func links(
        forTargetEndpoint targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkInventory {
        inventory(
            forTarget: targetEndpoint.sessionID,
            matching: { $0.grant.target == targetEndpoint }
        )
    }

    package func links(forTarget targetSessionID: UUID) -> DomainAgentSessionLinkInventory {
        inventory(
            forTarget: targetSessionID,
            matching: { $0.grant.target.sessionID == targetSessionID }
        )
    }

    private func inventory(
        forTarget targetSessionID: UUID,
        matching predicate: (LinkRecord) -> Bool
    ) -> DomainAgentSessionLinkInventory {
        #if DEBUG
            let scanStart = test_scanObserver.map { _ in ContinuousClock.now }
            var recordVisits = 0
            defer {
                if let scanStart {
                    test_scanObserver?(.init(kind: .inboundInventory, recordVisits: recordVisits, elapsed: scanStart.duration(to: .now)))
                }
            }
        #endif
        var items: [DomainAgentSessionLinkInventoryItem] = []
        for id in targets[targetSessionID]?.inboundLinkIDs ?? [] {
            guard let record = links[id] else { continue }
            #if DEBUG
                if scanStart != nil {
                    recordVisits += 1
                }
            #endif
            guard predicate(record), hasSourceConsent(record.grant) else { continue }
            items.append(inventoryItem(record, outbound: false))
        }
        items.sort(by: Self.orderedByObserver)
        return DomainAgentSessionLinkInventory(
            sessionID: targetSessionID,
            // Inbound membership, not this session's own outbound revision: a session can be both a
            // target and an observer, and the two counters must never alias.
            linkSetRevision: targetLinkSetRevisions[targetSessionID] ?? 0,
            authorityRevision: authorityRevision,
            items: items
        )
    }

    private static func orderedByTarget(
        _ lhs: DomainAgentSessionLinkInventoryItem,
        _ rhs: DomainAgentSessionLinkInventoryItem
    ) -> Bool {
        let lhsTarget: String = lhs.targetSessionID.uuidString
        let rhsTarget: String = rhs.targetSessionID.uuidString
        if lhsTarget != rhsTarget {
            return lhsTarget < rhsTarget
        }
        return lhs.linkID.uuidString < rhs.linkID.uuidString
    }

    private static func orderedByObserver(
        _ lhs: DomainAgentSessionLinkInventoryItem,
        _ rhs: DomainAgentSessionLinkInventoryItem
    ) -> Bool {
        let lhsObserver: String = lhs.observerSessionID.uuidString
        let rhsObserver: String = rhs.observerSessionID.uuidString
        if lhsObserver != rhsObserver {
            return lhsObserver < rhsObserver
        }
        return lhs.linkID.uuidString < rhs.linkID.uuidString
    }

    /// Notices recorded for one exact endpoint incarnation.
    package func recentRevocationNotices(
        forEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        recentRevocationNotices[endpoint] ?? []
    }

    /// Single-turn projection inputs for one exact endpoint incarnation.
    ///
    /// Membership on both sides, the peer incarnation of every listed grant, and this incarnation's
    /// notices are read together so a host projection can never mix snapshots or resolve a peer by
    /// session UUID.
    package func projectionInputs(
        forEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkEndpointProjectionInputs {
        let outbound = links(forObserverEndpoint: endpoint)
        let inbound = links(forTargetEndpoint: endpoint)
        var outboundTargetEndpoints: [UUID: DomainAgentSessionLinkEndpointIdentity] = [:]
        for item in outbound.items {
            guard let record = links[item.linkID] else { continue }
            outboundTargetEndpoints[item.linkID] = record.grant.target
        }
        var inboundObserverEndpoints: [UUID: DomainAgentSessionLinkEndpointIdentity] = [:]
        for item in inbound.items {
            guard let record = links[item.linkID] else { continue }
            inboundObserverEndpoints[item.linkID] = record.grant.observer
        }
        return DomainAgentSessionLinkEndpointProjectionInputs(
            outbound: outbound,
            inbound: inbound,
            outboundTargetEndpoints: outboundTargetEndpoints,
            inboundObserverEndpoints: inboundObserverEndpoints,
            activeOutboundObserverEndpoints: activeObservers,
            notices: recentRevocationNotices[endpoint] ?? [],
            communication: communicationPage(for: endpoint),
            messagesPeers: messagesPeers(for: endpoint)
        )
    }

    /// O(|endpoint's own pairs|) lookup of active Messages-only grants for one exact incarnation.
    /// Never scans unrelated pairs across the graph.
    private func messagesPeers(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> [DomainAgentSessionLinkMessagesPeer] {
        guard let pairs = communication.pairs[endpoint.sessionID], !pairs.isEmpty else { return [] }
        var peers: [DomainAgentSessionLinkMessagesPeer] = []
        for pair in pairs {
            for id in communication.ids[pair] ?? [] {
                guard let grant = links[id]?.grant, grant.level == .messages else { continue }
                let peer: DomainAgentSessionLinkEndpointIdentity
                if grant.observer == endpoint {
                    peer = grant.target
                } else if grant.target == endpoint {
                    peer = grant.observer
                } else {
                    continue
                }
                peers.append(DomainAgentSessionLinkMessagesPeer(
                    linkID: grant.id,
                    generation: grant.generation,
                    peerEndpoint: peer,
                    createdAt: grant.createdAt
                ))
            }
        }
        return peers.sorted { lhs, rhs in
            if lhs.peerEndpoint.sessionID != rhs.peerEndpoint.sessionID {
                return lhs.peerEndpoint.sessionID.uuidString < rhs.peerEndpoint.sessionID.uuidString
            }
            return lhs.linkID.uuidString < rhs.linkID.uuidString
        }
    }

    package func observerLinkSetRevision(_ observerSessionID: UUID) -> UInt64 {
        observerLinkSetRevisions[observerSessionID] ?? 0
    }

    package func targetLinkSetRevision(_ targetSessionID: UUID) -> UInt64 {
        targetLinkSetRevisions[targetSessionID] ?? 0
    }

    /// Group only oversight membership. Peer pages belong to projectionInputs(forEndpoint:),
    /// not the shared status/menu catalog. Additional endpoints receive real empty inventories for final
    /// agent publications, but never become retained catalog keys merely by being requested.
    package func presentationSnapshot(
        additionalEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [],
        communicationPageLimit: Int = 12,
        trackedPeerEndpointsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Set<DomainAgentSessionLinkEndpointIdentity>] = [:],
        excludingCommunicationReferencesBySessionID: [UUID: Set<DomainAgentSessionLinkReference>] = [:]
    ) -> DomainAgentSessionLinkPresentationSnapshot {
        #if DEBUG
            let scanStart = test_scanObserver.map { _ in ContinuousClock.now }
            var recordVisits = 0
            defer {
                if let scanStart {
                    test_scanObserver?(.init(kind: .presentationSnapshot, recordVisits: recordVisits, elapsed: scanStart.duration(to: .now)))
                }
            }
        #endif
        var outbound: [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkInventoryItem]] = [:]
        var inbound: [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkInventoryItem]] = [:]
        var targetEndpoints: [DomainAgentSessionLinkEndpointIdentity: [UUID: DomainAgentSessionLinkEndpointIdentity]] = [:]
        var observerEndpoints: [DomainAgentSessionLinkEndpointIdentity: [UUID: DomainAgentSessionLinkEndpointIdentity]] = [:]
        for ids in outboundLinksByEndpoint.values {
            for id in ids {
                #if DEBUG
                    if scanStart != nil {
                        recordVisits += 1
                    }
                #endif
                guard let record = links[id], hasSourceConsent(record.grant) else { continue }
                let grant = record.grant
                outbound[grant.observer, default: []].append(inventoryItem(record, outbound: true))
                inbound[grant.target, default: []].append(inventoryItem(record, outbound: false))
                targetEndpoints[grant.observer, default: [:]][grant.id] = grant.target
                observerEndpoints[grant.target, default: [:]][grant.id] = grant.observer
            }
        }
        let activeObservers = Set(outbound.keys)
        let endpoints = activeObservers.union(inbound.keys).union(recentRevocationNotices.keys)
        let requestedEndpoints = endpoints.union(additionalEndpoints)
        var inputs: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionLinkEndpointProjectionInputs] = [:]
        var communicationSnapshots: [DomainAgentSessionLinkEndpointIdentity: DomainAgentSessionCommunicationEndpointSnapshot] = [:]
        for endpoint in requestedEndpoints {
            inputs[endpoint] = DomainAgentSessionLinkEndpointProjectionInputs(
                outbound: DomainAgentSessionLinkInventory(
                    sessionID: endpoint.sessionID,
                    linkSetRevision: observerLinkSetRevisions[endpoint.sessionID] ?? 0,
                    authorityRevision: authorityRevision,
                    items: (outbound[endpoint] ?? []).sorted(by: Self.orderedByTarget)
                ),
                inbound: DomainAgentSessionLinkInventory(
                    sessionID: endpoint.sessionID,
                    linkSetRevision: targetLinkSetRevisions[endpoint.sessionID] ?? 0,
                    authorityRevision: authorityRevision,
                    items: (inbound[endpoint] ?? []).sorted(by: Self.orderedByObserver)
                ),
                outboundTargetEndpoints: targetEndpoints[endpoint] ?? [:],
                inboundObserverEndpoints: observerEndpoints[endpoint] ?? [:],
                activeOutboundObserverEndpoints: activeObservers,
                notices: recentRevocationNotices[endpoint] ?? [],
                messagesPeers: messagesPeers(for: endpoint)
            )
            communicationSnapshots[endpoint] = communicationSnapshot(
                for: endpoint,
                limit: communicationPageLimit,
                trackedPeerEndpoints: trackedPeerEndpointsByEndpoint[endpoint] ?? [],
                excludingReferences: excludingCommunicationReferencesBySessionID[endpoint.sessionID] ?? []
            )
        }
        return DomainAgentSessionLinkPresentationSnapshot(
            authorityRevision: authorityRevision,
            endpoints: endpoints,
            activeOutboundObserverEndpoints: activeObservers,
            inputs: inputs,
            communicationSnapshots: communicationSnapshots
        )
    }

    private func inventoryItem(_ record: LinkRecord, outbound: Bool) -> DomainAgentSessionLinkInventoryItem {
        DomainAgentSessionLinkInventoryItem(
            linkID: record.grant.id,
            generation: record.grant.generation,
            observerSessionID: record.grant.observer.sessionID,
            targetSessionID: record.grant.target.sessionID,
            displayName: outbound ? targets[record.grant.target.sessionID]?.snapshot.displayName : nil,
            capabilities: record.grant.capabilities,
            createdAt: record.grant.createdAt,
            sourceScopeID: record.grant.sourceScopeID,
            targetWorkspaceID: record.grant.target.workspaceID,
            level: record.grant.level
        )
    }

    /// Whether one exact observer incarnation currently holds an outbound link.
    ///
    /// This is the live input to outbound readiness and targetless `list` authorization, so it is
    /// endpoint-scoped: a second live incarnation of the same session UUID must not inherit the
    /// outbound inventory of the incarnation the user granted. Catalog visibility uses
    /// `hasActiveLink(endpoint:)` independently.
    ///
    /// There is deliberately **no** session-UUID overload. Every caller of this predicate is deciding
    /// whether a live caller may be granted a capability, and a UUID-scoped answer would say yes to
    /// an incarnation the user never authorized.
    package func hasActiveOutboundLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        (outboundLinksByEndpoint[observerEndpoint] ?? []).contains { id in
            guard let record = links[id] else { return false }
            return record.grant.observer == observerEndpoint && hasSourceConsent(record.grant)
        }
    }

    /// Samples only this exact endpoint's outbound records. The sample cannot confer any link
    /// capability or recognize a replacement grant; mutation must use the original record fence.
    package func outboundGrantCommit(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkOutboundCommit {
        let records = (outboundLinksByEndpoint[observerEndpoint] ?? []).compactMap { links[$0] }
            .filter { $0.grant.observer == observerEndpoint && hasSourceConsent($0.grant) }
            .map { ($0.grant, $0.revocationFence) }
        return .init(records: records, scopeConsent: scopeConsent, now: now)
    }

    /// Captured at actual catalog ingress and rechecked for a retained offer. Consent expiry can
    /// change advertisement without membership revisions; reads cached scope freshness in O(1)
    /// without scanning adjacent Messages or unscoped grants.
    package func catalogConsentExpiresAt(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Date? {
        let date = now()
        let currentRevision = scopeConsent?.publicationRevision ?? 0
        var earliest: Date?
        func consider(_ expiry: Date?) {
            guard let expiry, expiry > date else { return }
            earliest = earliest.map { min($0, expiry) } ?? expiry
        }
        if let outBuckets = outboundScopesByObserver[endpoint], !outBuckets.isEmpty {
            if let cached = outboundFreshnessByObserver[endpoint],
               cached.consentRevision == currentRevision,
               cached.earliestExpiry.map({ $0 > date }) ?? true
            {
                consider(cached.earliestExpiry)
            } else {
                #if DEBUG
                    test_catalogConsentIngressVisits += outBuckets.count
                #endif
                let requirements = outboundScopeRequirements(for: endpoint, buckets: outBuckets)
                consider(scopeConsent?.freshnessSnapshot(scopeRequirements: requirements, at: date).earliestExpiry)
            }
        }
        if let inBuckets = inboundScopesByTarget[endpoint], !inBuckets.isEmpty {
            if let cached = inboundFreshnessByTarget[endpoint],
               cached.consentRevision == currentRevision,
               cached.earliestExpiry.map({ $0 > date }) ?? true
            {
                consider(cached.earliestExpiry)
            } else {
                #if DEBUG
                    test_catalogConsentIngressVisits += inBuckets.count
                #endif
                let requirements = inboundScopeRequirements(for: endpoint, buckets: inBuckets)
                consider(scopeConsent?.freshnessSnapshot(scopeRequirements: requirements, at: date).earliestExpiry)
            }
        }
        let commFreshness = communication.freshness(for: endpoint)
        if commFreshness.oldestRevision == currentRevision {
            consider(commFreshness.earliestExpiry)
        }
        return earliest
    }

    /// Exact indexed relationship sample for a caller that must exclude its own unsettled
    /// activation-backed creations. Ordinary inbound grants cannot be those creations: the private
    /// bootstrap proof is restricted to a freshly allocated lane target, never the ordinary caller.
    package func activeDirectGrant(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        excludingOutboundTargets: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> DomainAgentSessionLinkGrant? {
        for id in outboundLinksByEndpoint[endpoint] ?? [] {
            if let grant = links[id]?.grant, grant.qualifiesForLane, grant.observer == endpoint, hasSourceConsent(grant),
               !excludingOutboundTargets.contains(grant.target)
            {
                return grant
            }
        }
        guard let target = targets[endpoint.sessionID], target.endpoint == endpoint else { return nil }
        for id in target.inboundLinkIDs {
            if let grant = links[id]?.grant, grant.qualifiesForLane, grant.target == endpoint, hasSourceConsent(grant) {
                return grant
            }
        }
        return nil
    }

    package func activeLinkReference(
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkReference? {
        for id in outboundLinksByEndpoint[observer] ?? [] {
            if let grant = links[id]?.grant, grant.target == target, hasSourceConsent(grant) {
                return DomainAgentSessionLinkReference(linkID: grant.id, generation: grant.generation)
            }
        }
        return nil
    }

    /// Presentation-only sample of this exact target's stored Manage grants. The existing
    /// commit fences keep revocation and source consent live across the actor hop.
    package func inboundManagePresentationProofs(
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> [DomainAgentSessionLinkCommitAuthorization] {
        guard !isDraining, !isShutDown,
              let target = targets[targetEndpoint.sessionID], target.endpoint == targetEndpoint else { return [] }
        return target.inboundLinkIDs.compactMap { id in
            guard let grant = links[id]?.grant, grant.target == targetEndpoint,
                  grant.capabilities.contains(.manage),
                  case let .success(lease) = authorize(
                      operation: .monitorRespond, observerEndpoint: grant.observer,
                      targetSessionID: targetEndpoint.sessionID
                  ), lease.linkID == grant.id, lease.linkGeneration == grant.generation else { return nil }
            return commitAuthorization(for: lease)
        }
    }

    /// Legacy observer/declaration predicate, never lane or communication eligibility.
    package func hasActiveLink(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        hasActiveObservation(endpoint: endpoint)
    }

    package func hasActiveObservation(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        if hasActiveOutboundLink(observerEndpoint: endpoint) {
            return true
        }
        guard let target = targets[endpoint.sessionID], target.endpoint == endpoint else { return false }
        return target.inboundLinkIDs.contains { id in
            guard let record = links[id] else { return false }
            return record.grant.target == endpoint && hasSourceConsent(record.grant)
        }
    }

    /// Authorizes the fixed inverse attention signal from one exact target endpoint.
    ///
    /// `liveEndpoints` is the bridge's already-resolved endpoint set. Stale exact observer or target
    /// incarnations are removed before selector cardinality is decided, so a dead grant cannot turn a
    /// sole live observer into a false ambiguity. The grant itself is the authority; this path never
    /// consults the observer-origin operation authorizer and never mints or checks a capability.
    package func authorizeRequestAttention(
        requesterEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerSessionID: UUID? = nil,
        liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> Result<RequestAttentionAuthorization, RequestAttentionAuthorizationError> {
        guard !isDraining, !isShutDown else { return .failure(.runtimeShuttingDown) }

        switch requestAttentionSelection(
            requesterEndpoint: requesterEndpoint,
            observerSessionID: observerSessionID,
            liveEndpoints: liveEndpoints
        ) {
        case let .selected(record):
            let grant = record.grant
            return .success(RequestAttentionAuthorization(
                runtimeID: runtimeID,
                runtimeGeneration: runtimeGeneration,
                reference: DomainAgentSessionLinkReference(
                    linkID: grant.id,
                    generation: grant.generation
                ),
                observer: grant.observer,
                target: grant.target,
                requestedObserverSessionID: observerSessionID,
                observerLinkSetRevision: observerLinkSetRevisions[grant.observer.sessionID] ?? 0,
                targetLinkSetRevision: targetLinkSetRevisions[grant.target.sessionID] ?? 0
            ))
        case .denied:
            return .failure(.denied)
        case let .ambiguous(candidateObserverSessionIDs, omittedCandidateCount):
            return .failure(.ambiguousObserver(
                candidateObserverSessionIDs: candidateObserverSessionIDs,
                omittedCandidateCount: omittedCandidateCount
            ))
        }
    }

    /// Revalidates an inverse attention proof immediately before observer-local reducer mutation.
    ///
    /// Besides runtime and exact generation fencing, this repeats the original selector decision using
    /// the caller's current live endpoint set. That repetition is load-bearing: a previously stale
    /// sibling grant can become live without changing authority membership, and must make a formerly
    /// sole or uniquely selected observer ambiguous before any occurrence is stored.
    package func validateRequestAttentionAuthorization(
        _ authorization: RequestAttentionAuthorization,
        liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> RequestAttentionAuthorizationError? {
        guard !isDraining, !isShutDown else { return .runtimeShuttingDown }
        guard authorization.runtimeID == runtimeID,
              authorization.runtimeGeneration == runtimeGeneration,
              authorization.observerLinkSetRevision
              == (observerLinkSetRevisions[authorization.observer.sessionID] ?? 0),
              authorization.targetLinkSetRevision
              == (targetLinkSetRevisions[authorization.target.sessionID] ?? 0)
        else { return .denied }

        switch requestAttentionSelection(
            requesterEndpoint: authorization.target,
            observerSessionID: authorization.requestedObserverSessionID,
            liveEndpoints: liveEndpoints
        ) {
        case let .selected(record):
            let grant = record.grant
            guard grant.id == authorization.reference.linkID,
                  grant.generation == authorization.reference.generation,
                  grant.observer == authorization.observer,
                  grant.target == authorization.target
            else { return .denied }
            return nil
        case .denied:
            return .denied
        case let .ambiguous(candidateObserverSessionIDs, omittedCandidateCount):
            return .ambiguousObserver(
                candidateObserverSessionIDs: candidateObserverSessionIDs,
                omittedCandidateCount: omittedCandidateCount
            )
        }
    }

    /// Selects one exact live inbound grant under request-attention's optional observer selector.
    ///
    /// The exact target inventory read is intentional. A UUID-scoped target inventory would let a
    /// rebound caller inherit the previous incarnation's inbound grants.
    private func requestAttentionSelection(
        requesterEndpoint: DomainAgentSessionLinkEndpointIdentity,
        observerSessionID: UUID?,
        liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) -> RequestAttentionSelection {
        let inbound = links(forTargetEndpoint: requesterEndpoint)
        let liveRecords = inbound.items.compactMap { item -> LinkRecord? in
            guard let record = links[item.linkID],
                  record.grant.generation == item.generation,
                  record.grant.target == requesterEndpoint,
                  liveEndpoints.contains(record.grant.target),
                  liveEndpoints.contains(record.grant.observer)
            else { return nil }
            return record
        }

        if let observerSessionID {
            let matches = liveRecords.filter { $0.grant.observer.sessionID == observerSessionID }
            guard !matches.isEmpty else { return .denied }
            guard matches.count == 1 else {
                // Explicit denials and ambiguities never enumerate observers.
                return .ambiguous(candidateObserverSessionIDs: [], omittedCandidateCount: 0)
            }
            return .selected(matches[0])
        }

        guard !liveRecords.isEmpty else { return .denied }
        guard liveRecords.count == 1 else {
            let allCandidateIDs = Set(liveRecords.map(\.grant.observer.sessionID))
                .sorted { $0.uuidString < $1.uuidString }
            let candidateIDs = Array(allCandidateIDs.prefix(Self.requestAttentionObserverCandidateLimit))
            return .ambiguous(
                candidateObserverSessionIDs: candidateIDs,
                omittedCandidateCount: allCandidateIDs.count - candidateIDs.count
            )
        }
        return .selected(liveRecords[0])
    }

    // MARK: - Authorization

    /// Issues a short-lived lease for one operation on one target.
    ///
    /// The caller must still revalidate both live endpoint identities before reading or mutating
    /// target state. An absent or mismatched grant returns `noActiveLink` so an unauthorized UUID is
    /// indistinguishable from a nonexistent one.
    ///
    /// The observer is an exact endpoint incarnation resolved from server-owned connection routing,
    /// never a session UUID: duplicate live incarnations of one session UUID are explicitly possible,
    /// and matching on the UUID alone would let the incarnation the user never authorized exercise
    /// the other's grant. The target stays UUID-addressed because that is what the caller names; the
    /// grant supplies its exact incarnation, and the caller revalidates it before use.
    package func authorize(
        operation: DomainAgentSessionTargetOperation,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID
    ) -> Result<DomainAgentSessionLinkLease, DomainAgentSessionLinkError> {
        guard !isDraining, !isShutDown else { return .failure(.runtimeShuttingDown) }
        guard operation.family == .monitor,
              !operation.isObserverScoped,
              let capability = operation.requiredMonitorCapability
        else {
            return .failure(.capabilityDenied)
        }
        let key = AuthorizationKey(observer: observerEndpoint, targetSessionID: targetSessionID)
        let ids = (authorizationLinks[key] ?? []).filter { id in
            links[id].map { hasSourceConsent($0.grant) } ?? false
        }
        guard ids.count == 1, let id = ids.first,
              let record = links[id], record.grant.observer == observerEndpoint,
              record.grant.target.sessionID == targetSessionID
        else {
            return .failure(.noActiveLink)
        }
        let elevationID = record.grant.capabilities.contains(capability) ? nil : capabilityElevation?.token(for: observerEndpoint.sessionID)
        guard record.grant.isObservation, record.grant.capabilities.contains(capability) || elevationID != nil else {
            return .failure(.capabilityDenied)
        }
        return .success(DomainAgentSessionLinkLease(
            leaseID: UUID(),
            runtimeID: runtimeID,
            runtimeGeneration: runtimeGeneration,
            linkID: record.grant.id,
            linkGeneration: record.grant.generation,
            capability: capability,
            observer: record.grant.observer,
            target: record.grant.target,
            issuedAt: now(),
            sourceScopeID: record.grant.sourceScopeID, elevationID: elevationID
        ))
    }

    /// Authorizes a targetless oversight operation against the caller's own outbound grant set and
    /// returns its authoritative inventory in one transition.
    ///
    /// `list` names no target, so it cannot present a per-target capability proof. It is available
    /// only while at least one outbound link remains; after the final revocation the caller receives
    /// the same indistinguishable denial as an ungranted caller.
    package func authorizeInventory(
        operation: DomainAgentSessionTargetOperation = .monitorList,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Result<DomainAgentSessionLinkInventory, DomainAgentSessionLinkError> {
        guard !isDraining, !isShutDown else { return .failure(.runtimeShuttingDown) }
        guard operation == .monitorList else { return .failure(.invalidRequest) }
        let decision = DomainAgentSessionOperationAuthorizer.authorizeObserverScoped(
            operation: operation,
            caller: .agentSession(observerEndpoint.sessionID),
            hasActiveOutboundLink: hasActiveOutboundLink(observerEndpoint: observerEndpoint)
        )
        guard decision.isAuthorized else { return .failure(.noActiveLink) }
        return .success(links(forObserverEndpoint: observerEndpoint))
    }

    /// Validates a previously issued lease against current authority state.
    package func validate(lease: DomainAgentSessionLinkLease) -> DomainAgentSessionLinkError? {
        guard !isShutDown else { return .runtimeShuttingDown }
        guard lease.runtimeID == runtimeID, lease.runtimeGeneration == runtimeGeneration else {
            return .endpointInvalidated
        }
        guard let record = links[lease.linkID], record.grant.generation == lease.linkGeneration else {
            return .linkRevoked
        }
        guard record.grant.observer == lease.observer, record.grant.target == lease.target else {
            return .endpointInvalidated
        }
        guard record.grant.sourceScopeID == lease.sourceScopeID, hasSourceConsent(record.grant) else { return .linkRevoked }
        guard record.grant.isObservation,
              record.grant.capabilities.contains(lease.capability)
              || (lease.elevationID != nil && capabilityElevation?.token(for: lease.observer.sessionID) == lease.elevationID)
        else { return .capabilityDenied }
        return nil
    }

    /// Issues an exact-grant publication fence while this actor still owns lease validation.
    package func commitAuthorization(for lease: DomainAgentSessionLinkLease) -> DomainAgentSessionLinkCommitAuthorization? {
        guard validate(lease: lease) == nil, let record = links[lease.linkID] else { return nil }
        return DomainAgentSessionLinkCommitAuthorization(
            lease: lease, fence: record.revocationFence, grant: record.grant,
            consent: scopeConsent, elevation: capabilityElevation, now: now
        )
    }

    /// One all-or-none actor transition at optional provider disclosure. Reuses the exact operation
    /// authorizer and Read-cursor lease validator; allocates no cursor and mutates no authority state.
    package func validateReadDisclosures(_ requirements: [DomainAgentSessionReadDisclosureRequirement]) -> Bool {
        readDisclosureAuthorizations(requirements) != nil
    }

    /// Returns live commit authorizations for every optional Read disclosure requirement so local
    /// handoff can revalidate all fences, consents, and elevations synchronously without escaping locks.
    package func readDisclosureAuthorizations(
        _ requirements: [DomainAgentSessionReadDisclosureRequirement]
    ) -> [DomainAgentSessionLinkCommitAuthorization]? {
        guard !isDraining, !isShutDown else { return nil }
        var authorizations: [DomainAgentSessionLinkCommitAuthorization] = []
        authorizations.reserveCapacity(requirements.count)
        for requirement in requirements {
            guard case let .success(lease) = authorize(
                operation: .monitorRead, observerEndpoint: requirement.observer,
                targetSessionID: requirement.target.sessionID
            ), lease.linkID == requirement.reference.linkID,
            lease.linkGeneration == requirement.reference.generation,
            lease.target == requirement.target,
            lease.capability == .read,
            let authorization = commitAuthorization(for: lease) else { return nil }
            authorizations.append(authorization)
        }
        return authorizations
    }

    /// Pins only the exact managed rows actually rendered, using the existing revocation/consent
    /// fence. The caller rechecks these authorizations synchronously at physical handoff.
    package func managedObservationAuthorizations(
        observer: DomainAgentSessionLinkEndpointIdentity,
        requirements: [DomainAgentSessionManagedObservationRequirement]
    ) -> [DomainAgentSessionLinkCommitAuthorization]? {
        guard !isDraining, !isShutDown, requirements.count <= 32 else { return nil }
        var authorizations: [DomainAgentSessionLinkCommitAuthorization] = []
        for requirement in requirements {
            guard let record = links[requirement.reference.linkID],
                  record.grant.generation == requirement.reference.generation,
                  record.grant.observer == observer, record.grant.target == requirement.target,
                  hasSourceConsent(record.grant), effectiveCapabilities(of: record.grant).contains(.manage)
            else { return nil }
            let lease = DomainAgentSessionLinkLease(
                leaseID: UUID(), runtimeID: runtimeID, runtimeGeneration: runtimeGeneration,
                linkID: record.grant.id, linkGeneration: record.grant.generation, capability: .manage,
                observer: observer, target: requirement.target, issuedAt: now(),
                sourceScopeID: record.grant.sourceScopeID,
                elevationID: record.grant.capabilities.contains(.manage) ? nil : capabilityElevation?.token(for: observer.sessionID)
            )
            guard let authorization = commitAuthorization(for: lease) else { return nil }
            authorizations.append(authorization)
        }
        return authorizations
    }

    /// Fences an observer-local batch before pending prompt disclosure. Every observation lease
    /// must still be exact; only grants with Manage may reveal a prompt body. A revoked member
    /// denies the whole batch rather than releasing a surviving sibling's prompt.
    package func managedObservationTargetsIfValid(
        leases: [DomainAgentSessionLinkLease]
    ) -> Set<UUID>? {
        var managed: Set<UUID> = []
        for lease in leases {
            guard validate(lease: lease) == nil,
                  let record = links[lease.linkID]
            else { return nil }
            if effectiveCapabilities(of: record.grant).contains(.manage) {
                managed.insert(lease.target.sessionID)
            }
        }
        return managed
    }

    // MARK: - Target publication

    /// Applies one sanitized target snapshot under high-water semantics so a late task crossing the
    /// actor boundary can never regress status.
    package func publishTargetSnapshot(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        snapshot: DomainAgentSessionObservationSnapshot,
        sourcePublicationSequence: UInt64,
        runFacts: AgentRunQuietFacts? = nil
    ) -> DomainAgentSessionLinkTargetChangeDisposition {
        guard !isShutDown else { return .shuttingDown }
        guard var record = targets[endpoint.sessionID] else { return .unknownTarget }
        guard record.endpoint == endpoint, snapshot.sessionID == endpoint.sessionID else {
            return .unknownTarget
        }
        guard sourcePublicationSequence > record.sourcePublicationHighWater else {
            return .stale(currentSourcePublicationSequence: record.sourcePublicationHighWater)
        }
        record.sourcePublicationHighWater = sourcePublicationSequence
        // Nil is an accepted producer value too. Update it before public equality can return.
        record.runFacts = runFacts
        let canonical = canonicalSnapshot(snapshot, previous: record.snapshot)
        let publishedStateChanged = !canonical.hasSamePublishedState(as: record.snapshot)
        // Accept private availability as well as run facts/high-water without creating public debt.
        record.snapshot = canonical
        guard publishedStateChanged else {
            targets[endpoint.sessionID] = record
            return .unchanged(changeSequence: record.changeSequence)
        }
        record.changeSequence = allocateChangeSequence(for: endpoint.sessionID)
        targets[endpoint.sessionID] = record

        let revision = advanceAuthorityRevision()
        publish(DomainAgentSessionLinkChangeEvent(
            kind: .targetStateChanged,
            authorityRevision: revision,
            targetSessionID: endpoint.sessionID
        ))
        wakeWaiters(forTargetSession: endpoint.sessionID)
        return .accepted(changeSequence: record.changeSequence)
    }

    private func canonicalSnapshot(
        _ incoming: DomainAgentSessionObservationSnapshot,
        previous: DomainAgentSessionObservationSnapshot?
    ) -> DomainAgentSessionObservationSnapshot {
        let isIdle = incoming.status == .idle && !incoming.hasPendingInteraction
        let idleSince: Date? = if isIdle {
            previous?.status == .idle && previous?.hasPendingInteraction == false
                ? previous?.idleSince ?? now()
                : now()
        } else {
            nil
        }
        return DomainAgentSessionObservationSnapshot(
            sessionID: incoming.sessionID,
            displayName: incoming.displayName,
            providerDisplayName: incoming.providerDisplayName,
            status: incoming.status,
            board: incoming.board,
            idleForSend: incoming.idleForSend,
            idleSince: idleSince,
            waitingOn: incoming.waitingOn,
            pendingInteractionKind: incoming.pendingInteractionKind,
            pendingApprovalID: incoming.pendingApprovalID,
            latestVisibleAssistantPreview: incoming.latestVisibleAssistantPreview,
            visibleRowCount: incoming.visibleRowCount,
            lastActivityAt: incoming.lastActivityAt,
            context: incoming.context
        )
    }

    package func observationSnapshot(
        forTargetEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkObservationEnvelope? {
        guard let record = targets[endpoint.sessionID], record.endpoint == endpoint else { return nil }
        return DomainAgentSessionLinkObservationEnvelope(
            endpoint: record.endpoint, sourcePublicationSequence: record.sourcePublicationHighWater,
            snapshot: record.snapshot, runFacts: record.runFacts
        )
    }

    /// Current authorized target state plus a freshly minted successor wait cursor.
    package func targetState(for lease: DomainAgentSessionLinkLease) -> DomainAgentSessionLinkTargetState? {
        guard validate(lease: lease) == nil else { return nil }
        return makeTargetState(linkID: lease.linkID)
    }

    /// Resolves retained wait handles only within the exact observer's current grants. The result
    /// supplies routing identities, not leases; execution must still authorize and validate each
    /// cursor. Lookup neither mints successors nor extends the lifetime of a retained handle.
    package func resolveWaitCursorTargets(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        cursors: [String]
    ) -> Result<[UUID], DomainAgentSessionLinkError> {
        guard !isDraining, !isShutDown else { return .failure(.runtimeShuttingDown) }
        guard !cursors.isEmpty, cursors.count <= Self.waitFanOutLimit,
              Set(cursors).count == cursors.count
        else { return .failure(.invalidRequest) }

        let linkIDs = outboundLinksByEndpoint[observerEndpoint] ?? []
        var sessionIDs: [UUID] = []
        var seenSessionIDs: Set<UUID> = []
        for cursor in cursors {
            let matches = linkIDs.compactMap { id -> LinkRecord? in
                guard let record = links[id], record.grant.observer == observerEndpoint,
                      record.waitCursors[cursor] != nil
                else { return nil }
                return record
            }
            guard matches.count == 1, let record = matches.first,
                  case let .success(lease) = authorize(
                      operation: .monitorWait,
                      observerEndpoint: observerEndpoint,
                      targetSessionID: record.grant.target.sessionID
                  ),
                  lease.linkID == record.grant.id,
                  lease.linkGeneration == record.grant.generation
            else { return .failure(.cursorExpired) }
            guard seenSessionIDs.insert(lease.target.sessionID).inserted else {
                return .failure(.invalidRequest)
            }
            sessionIDs.append(lease.target.sessionID)
        }
        return .success(sessionIDs)
    }

    private func makeTargetState(linkID: UUID) -> DomainAgentSessionLinkTargetState? {
        guard var record = links[linkID], record.grant.isObservation, hasSourceConsent(record.grant),
              let target = targets[record.grant.target.sessionID]
        else {
            return nil
        }
        let handle = mintWaitCursor(in: &record, changeSequence: target.changeSequence)
        links[linkID] = record
        return DomainAgentSessionLinkTargetState(
            sessionID: record.grant.target.sessionID,
            linkID: record.grant.id,
            linkGeneration: record.grant.generation,
            snapshot: target.snapshot,
            changeSequence: target.changeSequence,
            waitCursor: handle,
            targetWorkspaceID: record.grant.target.workspaceID
        )
    }

    private func mintWaitCursor(in record: inout LinkRecord, changeSequence: UInt64) -> String {
        let handle = Self.makeOpaqueHandle(prefix: "w")
        record.waitCursors[handle] = changeSequence
        record.waitCursorOrder.append(handle)
        while record.waitCursorOrder.count > Self.waitCursorsPerLinkLimit {
            let evicted = record.waitCursorOrder.removeFirst()
            record.waitCursors.removeValue(forKey: evicted)
        }
        return handle
    }

    private static func makeOpaqueHandle(prefix: String) -> String {
        "\(prefix)_\(UUID().uuidString.lowercased())\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
    }

    // MARK: - Wait

    /// Input supersedes only observational waits captured before it, never mutations or providers.
    package func acceptLocalInput(_ input: DomainAgentSessionLinkWaitInput) {
        let generation = max(localInputGenerations[input.endpoint, default: 0], input.generation)
        localInputGenerations[input.endpoint] = generation
        let ids = waiters.values.filter {
            $0.observerInput?.endpoint == input.endpoint
                && ($0.observerInput?.generation ?? generation) < generation
        }.map(\.id)
        for id in ids {
            resumeWaiter(id, outcome: .cancelled, includeTargets: false, interruptedByLocalInput: true)
        }
    }

    /// Lifecycle-only cleanup: an active grant or newer input keeps its generation fence.
    package func forgetLocalInput(_ input: DomainAgentSessionLinkWaitInput) -> Bool {
        guard localInputGenerations[input.endpoint] == input.generation,
              !hasActiveOutboundLink(observerEndpoint: input.endpoint) else { return false }
        localInputGenerations.removeValue(forKey: input.endpoint)
        return true
    }

    private func wasInterrupted(_ input: DomainAgentSessionLinkWaitInput?) -> Bool {
        guard let input else { return false }
        return input.generation < localInputGenerations[input.endpoint, default: 0]
    }

    /// Bounded, event-driven waiting. Never busy-polls and never runs a timer between events.
    ///
    /// Collection authorization is all-or-nothing, and the waiter slot on every included link is
    /// reserved atomically: if any slot is occupied, none is taken.
    package func wait(
        requests: [DomainAgentSessionLinkWaitRequest],
        until predicate: DomainAgentSessionLinkWaitPredicate = .change,
        timeoutSeconds: TimeInterval,
        deadline: ContinuousClock.Instant? = nil,
        observerInput: DomainAgentSessionLinkWaitInput? = nil,
        onAdmission: (@Sendable () -> Void)? = nil
    ) async -> DomainAgentSessionLinkWaitResult {
        guard !isDraining, !isShutDown else {
            return DomainAgentSessionLinkWaitResult(outcome: .shuttingDown, targets: [])
        }
        guard !requests.isEmpty, requests.count <= Self.waitFanOutLimit else {
            return DomainAgentSessionLinkWaitResult(outcome: .invalidRequest, targets: [])
        }
        var seenLinkIDs: Set<UUID> = []
        for request in requests {
            guard seenLinkIDs.insert(request.lease.linkID).inserted else {
                return DomainAgentSessionLinkWaitResult(outcome: .invalidRequest, targets: [])
            }
        }

        // 1. Authorize every requested target before returning any snapshot.
        for request in requests {
            if validate(lease: request.lease) != nil {
                return DomainAgentSessionLinkWaitResult(
                    outcome: .linkUnavailable(sessionID: request.lease.target.sessionID),
                    targets: []
                )
            }
            guard request.lease.capability == .wait else {
                return DomainAgentSessionLinkWaitResult(
                    outcome: .linkUnavailable(sessionID: request.lease.target.sessionID),
                    targets: []
                )
            }
            if let observerInput, request.lease.observer != observerInput.endpoint {
                return DomainAgentSessionLinkWaitResult(outcome: .invalidRequest, targets: [])
            }
        }

        // 2. Resolve baselines from caller-supplied cursors. A forged, stale, or evicted cursor is
        //    rejected rather than silently reinterpreted.
        var registrations: [WaitRegistration] = []
        registrations.reserveCapacity(requests.count)
        for request in requests {
            guard let record = links[request.lease.linkID],
                  let target = targets[record.grant.target.sessionID]
            else {
                return DomainAgentSessionLinkWaitResult(
                    outcome: .linkUnavailable(sessionID: request.lease.target.sessionID),
                    targets: []
                )
            }
            let baseline: UInt64
            if let cursor = request.cursor {
                guard let stored = record.waitCursors[cursor] else {
                    return DomainAgentSessionLinkWaitResult(
                        outcome: .cursorExpired(sessionID: record.grant.target.sessionID),
                        targets: []
                    )
                }
                baseline = stored
            } else {
                baseline = target.changeSequence
            }
            registrations.append(WaitRegistration(
                reference: DomainAgentSessionLinkReference(
                    linkID: record.grant.id,
                    generation: record.grant.generation
                ),
                targetSessionID: record.grant.target.sessionID,
                baselineChangeSequence: baseline
            ))
        }

        if wasInterrupted(observerInput) {
            return DomainAgentSessionLinkWaitResult(
                outcome: .cancelled, targets: [], interruptedByLocalInput: true
            )
        }
        // 3. Immediate resolution in request order.
        if let outcome = firstSatisfiedOutcome(registrations: registrations, predicate: predicate) {
            onAdmission?()
            return waitResult(outcome: outcome, registrations: registrations)
        }
        // Admission may have suspended in the app before the authority received this request.
        let clock = ContinuousClock()
        let relativeDeadline = clock.now.advanced(by: .nanoseconds(DomainAgentWaitTimeout.nanoseconds(timeoutSeconds)))
        let waitDeadline = min(deadline ?? relativeDeadline, relativeDeadline)
        if waitDeadline <= clock.now {
            onAdmission?()
            return waitResult(outcome: .timedOut, registrations: registrations)
        }

        // 4. Atomically reserve the one waiter slot on every included link.
        if let conflict = registrations.first(where: { links[$0.reference.linkID]?.activeWaiterID != nil }) {
            return DomainAgentSessionLinkWaitResult(
                outcome: .waitAlreadyPending(conflictingSessionID: conflict.targetSessionID),
                targets: []
            )
        }

        let waiterID = UUID()
        let observerSessionID = requests[0].lease.observer.sessionID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, !isDraining, !isShutDown else {
                    continuation.resume(returning: DomainAgentSessionLinkWaitResult(
                        outcome: Task.isCancelled ? .cancelled : .shuttingDown,
                        targets: []
                    ))
                    return
                }
                // Re-check after the continuation hop: state may have advanced.
                for registration in registrations {
                    guard let record = links[registration.reference.linkID],
                          record.grant.generation == registration.reference.generation
                    else {
                        continuation.resume(returning: DomainAgentSessionLinkWaitResult(
                            outcome: .linkUnavailable(sessionID: registration.targetSessionID),
                            targets: []
                        ))
                        return
                    }
                    if record.activeWaiterID != nil {
                        continuation.resume(returning: DomainAgentSessionLinkWaitResult(
                            outcome: .waitAlreadyPending(conflictingSessionID: registration.targetSessionID),
                            targets: []
                        ))
                        return
                    }
                }
                if wasInterrupted(observerInput) {
                    continuation.resume(returning: DomainAgentSessionLinkWaitResult(
                        outcome: .cancelled, targets: [], interruptedByLocalInput: true
                    ))
                    return
                }
                if let outcome = firstSatisfiedOutcome(registrations: registrations, predicate: predicate) {
                    onAdmission?()
                    continuation.resume(returning: waitResult(outcome: outcome, registrations: registrations))
                    return
                }

                let timeoutTask = Task { [weak self] in
                    do {
                        try await clock.sleep(until: waitDeadline, tolerance: .milliseconds(50))
                        await self?.timeoutWaiter(waiterID)
                    } catch {}
                }
                for registration in registrations {
                    links[registration.reference.linkID]?.activeWaiterID = waiterID
                }
                waiters[waiterID] = Waiter(
                    id: waiterID,
                    observerSessionID: observerSessionID,
                    observerInput: observerInput,
                    predicate: predicate,
                    registrations: registrations,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                onAdmission?()
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    private func firstSatisfiedOutcome(
        registrations: [WaitRegistration],
        predicate: DomainAgentSessionLinkWaitPredicate
    ) -> DomainAgentSessionLinkWaitOutcome? {
        for registration in registrations {
            guard let target = targets[registration.targetSessionID] else { continue }
            switch predicate {
            case .change:
                if target.changeSequence > registration.baselineChangeSequence {
                    return .changed(sessionID: registration.targetSessionID)
                }
            case .idle:
                if target.snapshot.status == .idle, !target.snapshot.hasPendingInteraction {
                    return .idle(sessionID: registration.targetSessionID)
                }
            case .sendable:
                // Reports the same `.idle` outcome on purpose: `idleForSend` is only ever published
                // for a target that is already status-idle with no pending interaction, so "idle" is
                // true of every wake this predicate produces. The caller asked for send-readiness and
                // the returned snapshot carries `idle_for_send`, so no separate result name is owed.
                if target.snapshot.idleForSend {
                    return .idle(sessionID: registration.targetSessionID)
                }
            }
        }
        return nil
    }

    /// Successor cursors for every authorized target, in request order.
    ///
    /// A missing row is never compacted away: the response must either carry one entry per originally
    /// authorized target or become an explicit terminal disposition, otherwise a caller holding a
    /// multi-target cursor map would silently lose a target and stop waiting on it.
    private enum SuccessorAssembly {
        case complete([DomainAgentSessionLinkTargetState])
        case missing(sessionID: UUID)
    }

    private func successorTargetStates(for registrations: [WaitRegistration]) -> SuccessorAssembly {
        var states: [DomainAgentSessionLinkTargetState] = []
        states.reserveCapacity(registrations.count)
        for registration in registrations {
            guard let record = links[registration.reference.linkID],
                  record.grant.generation == registration.reference.generation,
                  let state = makeTargetState(linkID: registration.reference.linkID)
            else {
                return .missing(sessionID: registration.targetSessionID)
            }
            states.append(state)
        }
        return .complete(states)
    }

    /// Builds a result that keeps every authorized target, downgrading to a terminal disposition when
    /// the successor set cannot be completed.
    private func waitResult(
        outcome: DomainAgentSessionLinkWaitOutcome,
        registrations: [WaitRegistration]
    ) -> DomainAgentSessionLinkWaitResult {
        switch successorTargetStates(for: registrations) {
        case let .complete(states):
            DomainAgentSessionLinkWaitResult(outcome: outcome, targets: states)
        case let .missing(sessionID):
            DomainAgentSessionLinkWaitResult(outcome: .linkUnavailable(sessionID: sessionID), targets: [])
        }
    }

    private func wakeWaiters(forTargetSession targetSessionID: UUID) {
        let candidates = waiters.values.filter { waiter in
            waiter.registrations.contains { $0.targetSessionID == targetSessionID }
        }
        for waiter in candidates {
            guard let outcome = firstSatisfiedOutcome(
                registrations: waiter.registrations,
                predicate: waiter.predicate
            ) else {
                continue
            }
            resumeWaiter(waiter.id, outcome: outcome, includeTargets: true)
        }
    }

    private func timeoutWaiter(_ waiterID: UUID) {
        resumeWaiter(waiterID, outcome: .timedOut, includeTargets: true)
    }

    private func cancelWaiter(_ waiterID: UUID) {
        resumeWaiter(waiterID, outcome: .cancelled, includeTargets: false)
    }

    /// Removes the aggregate waiter from every sibling link before resuming it exactly once.
    private func resumeWaiter(
        _ waiterID: UUID,
        outcome: DomainAgentSessionLinkWaitOutcome,
        includeTargets: Bool,
        interruptedByLocalInput: Bool = false
    ) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        for registration in waiter.registrations
            where links[registration.reference.linkID]?.activeWaiterID == waiterID
        {
            links[registration.reference.linkID]?.activeWaiterID = nil
        }
        waiter.timeoutTask?.cancel()
        let result = includeTargets
            ? waitResult(outcome: outcome, registrations: waiter.registrations)
            : DomainAgentSessionLinkWaitResult(
                outcome: outcome, targets: [], interruptedByLocalInput: interruptedByLocalInput
            )
        waiter.continuation.resume(returning: result)
    }

    // MARK: - Read cursors

    package func openReadCursor(
        lease: DomainAgentSessionLinkLease,
        anchor: DomainAgentSessionLinkReadAnchor,
        direction: DomainAgentSessionLinkReadDirection
    ) -> Result<DomainAgentSessionLinkReadCursorState, DomainAgentSessionLinkError> {
        guard !isDraining, !isShutDown else { return .failure(.runtimeShuttingDown) }
        if let error = validate(lease: lease) {
            return .failure(error)
        }
        guard lease.capability == .read else { return .failure(.capabilityDenied) }
        guard var record = links[lease.linkID] else { return .failure(.linkRevoked) }

        let state = DomainAgentSessionLinkReadCursorState(
            handle: Self.makeOpaqueHandle(prefix: "r"),
            linkID: record.grant.id,
            linkGeneration: record.grant.generation,
            targetSessionID: record.grant.target.sessionID,
            direction: direction,
            anchor: anchor
        )
        record.readCursors[state.handle] = state
        record.readCursorOrder.append(state.handle)
        while record.readCursorOrder.count > Self.readCursorsPerLinkLimit {
            let evicted = record.readCursorOrder.removeFirst()
            record.readCursors.removeValue(forKey: evicted)
        }
        links[lease.linkID] = record
        return .success(state)
    }

    /// Resolves an opaque read cursor. Old runtime generations, revoked/re-linked generations, wrong
    /// targets, forged handles, and LRU-evicted handles all return `expired`.
    package func resolveReadCursor(
        lease: DomainAgentSessionLinkLease,
        opaqueCursor: String
    ) -> DomainAgentSessionLinkReadCursorDisposition {
        guard !isShutDown, validate(lease: lease) == nil, lease.capability == .read else {
            return .expired
        }
        guard var record = links[lease.linkID],
              let state = record.readCursors[opaqueCursor],
              state.linkGeneration == record.grant.generation,
              state.targetSessionID == record.grant.target.sessionID
        else {
            return .expired
        }
        // Touch for LRU recency.
        if let index = record.readCursorOrder.firstIndex(of: opaqueCursor) {
            record.readCursorOrder.remove(at: index)
            record.readCursorOrder.append(opaqueCursor)
            links[lease.linkID] = record
        }
        return .resolved(state)
    }

    // MARK: - Send reservations

    /// Atomically returns a prior receipt, an in-progress marker, a ledger-full rejection, a digest
    /// conflict, or a new reservation bound to `(link generation, idempotency key, message digest)`.
    package func beginSend(
        lease: DomainAgentSessionLinkLease,
        idempotencyKey: String,
        messageDigest: String
    ) -> DomainAgentSessionLinkSendReservationDisposition {
        guard !isDraining, !isShutDown else { return .rejected(.runtimeShuttingDown) }
        if let error = validate(lease: lease) {
            return .rejected(error)
        }
        guard Self.leaseMayUseSendLedger(lease) else { return .rejected(.capabilityDenied) }
        let trimmedKey = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty,
              trimmedKey.utf8.count <= DomainAgentSessionLinkTextBudget.idempotencyKeyMaxBytes,
              !messageDigest.isEmpty,
              messageDigest.utf8.count <= DomainAgentSessionLinkTextBudget.messageDigestMaxBytes
        else {
            return .rejected(.invalidRequest)
        }

        let key = SendLedgerKey(
            linkID: lease.linkID,
            linkGeneration: lease.linkGeneration,
            idempotencyKey: trimmedKey
        )
        if let existing = sendLedger[key] {
            guard existing.reservation.messageDigest == messageDigest else { return .conflict }
            // Checked before the receipt so a tombstone is never mistaken for an undelivered retry.
            if existing.isIndeterminate {
                return .indeterminate
            }
            if let receipt = existing.receipt {
                guard case let .send(sendReceipt) = receipt else { return .conflict }
                return .duplicate(sendReceipt.markedDuplicate())
            }
            return .inProgress
        }

        // Reported separately: saturation clears on its own as sends settle, exhaustion does not clear
        // until a link generation is revoked or the runtime restarts. Collapsing them would tell a
        // caller to retry a rejection that can only ever be re-rejected.
        let inFlight = sendLedger.values.count(where: { !$0.isSettled })
        guard inFlight < Self.inFlightSendLimit else { return .inFlightLimitReached }
        let retained = sendLedger.values.filter(\.isSettled).count
        guard retained < Self.retainedSendOutcomeLimit else { return .retainedOutcomeLimitReached }

        // A restricted grant can authorize send natively but need elevation for managed framing.
        // Choose framing from the very token we retain; never refresh an already elevated lease.
        guard let grant = links[lease.linkID]?.grant else { return .rejected(.linkRevoked) }
        let nativeManagement = grant.capabilities.contains(.manage)
        let managementElevationID = nativeManagement ? nil : lease.elevationID ?? capabilityElevation?.token(for: lease.observer.sessionID)
        let reservation = DomainAgentSessionLinkSendReservation(
            id: UUID(),
            linkID: lease.linkID,
            linkGeneration: lease.linkGeneration,
            observerSessionID: lease.observer.sessionID,
            targetSessionID: lease.target.sessionID,
            idempotencyKey: trimmedKey,
            messageDigest: messageDigest,
            hasManagement: nativeManagement || managementElevationID != nil
        )
        sendLedger[key] = SendLedgerEntry(
            lease: lease, managementElevationID: managementElevationID,
            reservation: reservation, isCommitted: false, receipt: nil
        )
        sendLedgerOrder.append(key)
        return .reserved(reservation)
    }

    /// Reserves a Manage-gated stop in the same link-generation ledger used by send and steer.
    package func beginStop(
        lease: DomainAgentSessionLinkLease,
        idempotencyKey: String
    ) -> DomainAgentSessionLinkStopReservationDisposition {
        guard lease.capability == .manage else { return .rejected(.capabilityDenied) }
        switch beginSend(
            lease: lease,
            idempotencyKey: idempotencyKey,
            messageDigest: Self.stopMessageDigest
        ) {
        case let .reserved(reservation): return .reserved(reservation)
        case .duplicate: return .conflict
        case .inProgress: return .inProgress
        case .indeterminate: return .indeterminate
        case .conflict:
            let key = SendLedgerKey(
                linkID: lease.linkID,
                linkGeneration: lease.linkGeneration,
                idempotencyKey: idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            if let entry = sendLedger[key],
               entry.reservation.messageDigest == Self.stopMessageDigest,
               case let .stop(receipt)? = entry.receipt
            {
                return .duplicate(receipt.markedDuplicate())
            }
            return .conflict
        case .inFlightLimitReached: return .inFlightLimitReached
        case .retainedOutcomeLimitReached: return .retainedOutcomeLimitReached
        case let .rejected(error): return .rejected(error)
        }
    }

    /// Retains a stop answer only for the original reservation and exact authorized target.
    package func completeStop(
        reservation: DomainAgentSessionLinkSendReservation,
        receipt: DomainAgentSessionLinkStopReceipt
    ) {
        let key = ledgerKey(for: reservation)
        guard var entry = sendLedger[key],
              entry.reservation == reservation,
              reservation.messageDigest == Self.stopMessageDigest,
              receipt.requestID == reservation.id,
              receipt.targetSessionID == reservation.targetSessionID,
              entry.isCommitted,
              !entry.isSettled
        else { return }
        entry.receipt = .stop(receipt)
        guard links[reservation.linkID]?.grant.generation == reservation.linkGeneration else {
            sendLedger.removeValue(forKey: key)
            sendLedgerOrder.removeAll { $0 == key }
            return
        }
        sendLedger[key] = entry
    }

    private static let stopMessageDigest = DomainContentDigest.sha256(
        Data("agent_session_link.stop/v1".utf8)
    )

    /// Non-mutating ledger lookup for one exact lease, key, and digest.
    ///
    /// Reserves nothing, so a queued send can learn that its key is already spent — or already
    /// conflicting — without occupying an in-flight slot for the whole time its message sits waiting
    /// for the target to become sendable. The disposition order deliberately mirrors `beginSend`, so
    /// the two can never disagree about what a stored entry means.
    package func probeSend(
        lease: DomainAgentSessionLinkLease,
        idempotencyKey: String,
        messageDigest: String
    ) -> DomainAgentSessionLinkSendLedgerProbe {
        guard !isDraining, !isShutDown else { return .rejected(.runtimeShuttingDown) }
        if let error = validate(lease: lease) {
            return .rejected(error)
        }
        guard Self.leaseMayUseSendLedger(lease) else { return .rejected(.capabilityDenied) }
        let trimmedKey = idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty,
              trimmedKey.utf8.count <= DomainAgentSessionLinkTextBudget.idempotencyKeyMaxBytes,
              !messageDigest.isEmpty,
              messageDigest.utf8.count <= DomainAgentSessionLinkTextBudget.messageDigestMaxBytes
        else {
            return .rejected(.invalidRequest)
        }
        guard let existing = sendLedger[SendLedgerKey(
            linkID: lease.linkID,
            linkGeneration: lease.linkGeneration,
            idempotencyKey: trimmedKey
        )] else {
            return .unused
        }
        guard existing.reservation.messageDigest == messageDigest else { return .conflict }
        // Checked before the receipt for the same reason `beginSend` does it: a tombstone must never
        // be mistaken for an undelivered retry.
        if existing.isIndeterminate {
            return .indeterminate
        }
        if let receipt = existing.receipt {
            guard case let .send(sendReceipt) = receipt else { return .conflict }
            return .duplicate(sendReceipt.markedDuplicate())
        }
        return .inProgress
    }

    /// Only a send lease or a management lease may reserve in the shared idempotency ledger: a steer
    /// is a managed delivery and shares the same exactly-once bookkeeping as a send.
    private static func leaseMayUseSendLedger(_ lease: DomainAgentSessionLinkLease) -> Bool {
        lease.capability == .sendWhenIdle || lease.capability == .manage
    }

    /// The authorization linearization fence.
    ///
    /// A manual revocation that wins this race cancels the send with no transcript mutation. A commit
    /// that wins first is allowed to settle even if manual Stop follows; lifecycle invalidation may
    /// still abort it later because the endpoint no longer exists.
    ///
    /// `requiresManagement` makes the user's management delegation part of the same fence: a managed
    /// delivery whose delegation was withdrawn before this point is refused with nothing delivered,
    /// and its uncommitted reservation is released so the key may be retried.
    package func commitSendAuthorization(
        reservation: DomainAgentSessionLinkSendReservation,
        linkGeneration: UInt64,
        requiresManagement: Bool = false
    ) -> DomainAgentSessionLinkSendCommitDisposition {
        guard !isShutDown else { return .shuttingDown }
        let key = ledgerKey(for: reservation)
        // Link liveness is the fence, checked before the ledger lookup: revocation eagerly drops the
        // uncommitted reservation, so an absent entry on a dead generation still means `linkRevoked`
        // rather than an unknown reservation.
        guard reservation.linkGeneration == linkGeneration,
              let record = links[reservation.linkID],
              record.grant.generation == linkGeneration, hasSourceConsent(record.grant)
        else {
            if let entry = sendLedger[key], entry.reservation.id == reservation.id, !entry.isCommitted {
                sendLedger.removeValue(forKey: key)
                sendLedgerOrder.removeAll { $0 == key }
            }
            return .linkRevoked
        }
        guard var entry = sendLedger[key], entry.reservation.id == reservation.id else {
            return .unknownReservation
        }
        let requiredElevation = entry.lease.elevationID ?? (requiresManagement ? entry.managementElevationID : nil)
        let elevationRevoked = requiredElevation.map { capabilityElevation?.token(for: entry.lease.observer.sessionID) != $0 } ?? false
        if (requiresManagement && !entry.reservation.hasManagement) || elevationRevoked {
            if !entry.isCommitted {
                sendLedger[key] = nil
                sendLedgerOrder.removeAll { $0 == key }
            }
            return requiresManagement ? .managementRevoked : .linkRevoked
        }
        entry.isCommitted = true
        sendLedger[key] = entry
        return .committed
    }

    /// Settles a committed reservation with its stable receipt.
    ///
    /// When the owning link generation is already terminal the receipt is not retained: nothing can
    /// reference it again, and retaining it would leak a ledger slot for the runtime's lifetime.
    package func completeSend(
        reservation: DomainAgentSessionLinkSendReservation,
        receipt: DomainAgentSessionLinkSendReceipt
    ) {
        let key = ledgerKey(for: reservation)
        guard var entry = sendLedger[key], entry.reservation.id == reservation.id,
              !entry.isSettled, entry.reservation.messageDigest != Self.stopMessageDigest
        else { return }
        entry.receipt = .send(receipt)
        guard links[reservation.linkID]?.grant.generation == reservation.linkGeneration else {
            sendLedger.removeValue(forKey: key)
            sendLedgerOrder.removeAll { $0 == key }
            return
        }
        sendLedger[key] = entry
    }

    /// Settles a reservation whose durable outcome could not be determined.
    ///
    /// Persistence failure is not automatically "undelivered": the failed write may already have
    /// committed the row, and the compensating removal can fail too. Abandoning such a reservation
    /// would release the key for a fresh delivery that could duplicate a row already on disk, so the
    /// entry is instead retained as a terminal tombstone. It carries no receipt, so a retry replays
    /// no delivery either.
    ///
    /// Retention follows the same generation rule as `completeSend`: nothing can reference a
    /// terminal generation again, so its tombstone is dropped rather than leaking a ledger slot.
    package func settleIndeterminateSend(reservation: DomainAgentSessionLinkSendReservation) {
        let key = ledgerKey(for: reservation)
        guard var entry = sendLedger[key], entry.reservation.id == reservation.id, !entry.isSettled
        else {
            return
        }
        entry.isIndeterminate = true
        guard links[reservation.linkID]?.grant.generation == reservation.linkGeneration else {
            sendLedger.removeValue(forKey: key)
            sendLedgerOrder.removeAll { $0 == key }
            return
        }
        sendLedger[key] = entry
    }

    /// Releases an uncommitted or failed reservation so a later retry with the same key may proceed.
    /// It never retains an outcome, so no duplicate receipt can be replayed for a delivery that never
    /// happened.
    ///
    /// Only valid when the delivery provably did not commit. A failure that may have written durably
    /// must use `settleIndeterminateSend` instead.
    package func abandonSend(reservation: DomainAgentSessionLinkSendReservation) {
        let key = ledgerKey(for: reservation)
        guard let entry = sendLedger[key], entry.reservation.id == reservation.id, !entry.isSettled else {
            return
        }
        sendLedger.removeValue(forKey: key)
        sendLedgerOrder.removeAll { $0 == key }
    }

    package func storedSendReceipt(
        reservation: DomainAgentSessionLinkSendReservation
    ) -> DomainAgentSessionLinkSendReceipt? {
        guard case let .send(receipt)? = sendLedger[ledgerKey(for: reservation)]?.receipt else {
            return nil
        }
        return receipt
    }

    /// The live link and key whose receipt says this message was accepted. The key stays spent.
    package func acceptedSend(ofItem itemID: UUID) -> (reference: DomainAgentSessionLinkReference, idempotencyKey: String)? {
        let id = itemID.uuidString
        let match = sendLedger.first { _, entry in
            if case let .send(receipt)? = entry.receipt { receipt.targetItemID == id } else { false }
        }
        return match.map { key, _ in (.init(linkID: key.linkID, generation: key.linkGeneration), key.idempotencyKey) }
    }

    private func ledgerKey(for reservation: DomainAgentSessionLinkSendReservation) -> SendLedgerKey {
        SendLedgerKey(
            linkID: reservation.linkID,
            linkGeneration: reservation.linkGeneration,
            idempotencyKey: reservation.idempotencyKey
        )
    }

    // MARK: - Revocation

    /// Without an intent store, revocation itself is the lane retirement commit. Validate
    /// the original Manage lease in this actor turn, before touching the grant or its fence.
    package func revokeForLaneRetirement(lease: DomainAgentSessionLinkLease) -> DomainAgentSessionLinkRevocationDisposition? {
        guard lease.capability == .manage, validate(lease: lease) == nil,
              !hasOtherRelationship(forSessionID: lease.target.sessionID, excluding: lease.reference)
        else { return nil }
        return revoke(linkID: lease.linkID, generation: lease.linkGeneration, reason: .userRequested)
    }

    package func revoke(
        linkID: UUID,
        generation: UInt64,
        reason: DomainAgentSessionLinkRevocationReason
    ) -> DomainAgentSessionLinkRevocationDisposition {
        guard let record = links[linkID], record.grant.generation == generation else {
            return .notFound
        }
        let notices = revokeLinks(withIDs: [linkID], reason: reason)
        guard let notice = notices.first else { return .notFound }
        return .revoked(notice)
    }

    /// Revokes every link whose observer or target endpoint incarnation exactly matches `endpoint`.
    ///
    /// `notNewerThanAuthorityRevision` makes a stale lifecycle observation unable to remove a link
    /// that was activated after that observation was taken.
    @discardableResult
    package func invalidate(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        reason: DomainAgentSessionLinkRevocationReason,
        notNewerThanAuthorityRevision: UInt64? = nil
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        let affected = relationshipIDs(for: endpoint.sessionID).compactMap { links[$0] }
            .filter { $0.grant.observer == endpoint || $0.grant.target == endpoint }
            .filter { isNotNewer($0.activationAuthorityRevision, than: notNewerThanAuthorityRevision) }
            .map(\.grant.id)
        dropPendingReservations(notNewerThan: notNewerThanAuthorityRevision) { $0 == endpoint }
        if notNewerThanAuthorityRevision == nil, communication.eligible[endpoint.sessionID] == endpoint {
            communication.setEligible(nil, for: endpoint.sessionID)
        }
        return revokeLinks(withIDs: Set(affected), reason: reason, notNewerThan: notNewerThanAuthorityRevision)
    }

    private func isNotNewer(_ revision: UInt64, than limit: UInt64?) -> Bool {
        guard let limit else { return true }
        return revision <= limit
    }

    /// Drops matching pending reservations, honouring the same staleness fence used for active links
    /// so a late lifecycle observation cannot cancel a reservation created after it was taken.
    private func dropPendingReservations(
        notNewerThan limit: UInt64?,
        matching predicate: (DomainAgentSessionLinkEndpointIdentity) -> Bool
    ) {
        for edit in pairReservations.values where isNotNewer(edit.revision, than: limit) {
            if predicate(edit.expected.first) || predicate(edit.expected.second) {
                abandonPairEdit(edit)
            }
        }
        pendingReservations = pendingReservations.filter { _, reservation in
            guard predicate(reservation.observer) || predicate(reservation.target) else { return true }
            return !isNotNewer(reservation.reservedAtAuthorityRevision, than: limit)
        }
    }

    /// Revokes every link touching `sessionID` regardless of incarnation. Used when the session is
    /// known to be gone (delete, tab close) rather than merely rebound.
    @discardableResult
    package func invalidateSession(
        sessionID: UUID,
        reason: DomainAgentSessionLinkRevocationReason,
        notNewerThanAuthorityRevision: UInt64? = nil
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        let affected = relationshipIDs(for: sessionID).compactMap { links[$0] }
            .filter { isNotNewer($0.activationAuthorityRevision, than: notNewerThanAuthorityRevision) }
            .map(\.grant.id)
        dropPendingReservations(notNewerThan: notNewerThanAuthorityRevision) { $0.sessionID == sessionID }
        if notNewerThanAuthorityRevision == nil {
            communication.setEligible(nil, for: sessionID)
        }
        return revokeLinks(withIDs: Set(affected), reason: reason, notNewerThan: notNewerThanAuthorityRevision)
    }

    @discardableResult
    package func invalidateWindow(
        windowID: Int,
        reason: DomainAgentSessionLinkRevocationReason,
        notNewerThanAuthorityRevision: UInt64? = nil
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        let affected = links.values
            .filter { $0.grant.observer.windowID == windowID || $0.grant.target.windowID == windowID }
            .filter { isNotNewer($0.activationAuthorityRevision, than: notNewerThanAuthorityRevision) }
            .map(\.grant.id)
        dropPendingReservations(notNewerThan: notNewerThanAuthorityRevision) { $0.windowID == windowID }
        if notNewerThanAuthorityRevision == nil {
            for (id, endpoint) in communication.eligible where endpoint.windowID == windowID {
                communication.setEligible(nil, for: id)
            }
        }
        return revokeLinks(withIDs: Set(affected), reason: reason, notNewerThan: notNewerThanAuthorityRevision)
    }

    @discardableResult
    package func invalidateWorkspace(
        workspaceID: UUID,
        windowID: Int? = nil,
        reason: DomainAgentSessionLinkRevocationReason,
        notNewerThanAuthorityRevision: UInt64? = nil
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        func matches(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
            guard endpoint.workspaceID == workspaceID else { return false }
            guard let windowID else { return true }
            return endpoint.windowID == windowID
        }
        let affected = links.values
            .filter { matches($0.grant.observer) || matches($0.grant.target) }
            .filter { isNotNewer($0.activationAuthorityRevision, than: notNewerThanAuthorityRevision) }
            .map(\.grant.id)
        dropPendingReservations(notNewerThan: notNewerThanAuthorityRevision, matching: matches)
        if notNewerThanAuthorityRevision == nil {
            for (id, endpoint) in communication.eligible where matches(endpoint) {
                communication.setEligible(nil, for: id)
            }
        }
        return revokeLinks(withIDs: Set(affected), reason: reason, notNewerThan: notNewerThanAuthorityRevision)
    }

    @discardableResult
    private func revokeLinks(
        withIDs linkIDs: Set<UUID>,
        reason: DomainAgentSessionLinkRevocationReason,
        notNewerThan limit: UInt64? = nil
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        let removed = linkIDs.compactMap { links[$0]?.grant }
        guard !removed.isEmpty else { return [] }
        let pairs = Set(removed.map(\.pair))
        // Bounded lifecycle sweeps already dropped matching reservations through their
        // cutoff. Don't cancel a newer independent reverse Add by unordered pair here.
        // Reconcile still retires edits whose expected three-slot snapshot just changed.
        if limit == nil {
            cancelPendingEdits(for: pairs)
        }
        let notices = detach(linkIDs, reason: reason)
        let revision = advanceAuthorityRevision()
        let affected = reconcile(pairs, committed: true).union(removed.flatMap { [$0.observer, $0.target] })
        for id in Set(removed.filter(\.isObservation).map(\.target.sessionID)) {
            advanceTargetLinkSetRevision(id)
        }
        for id in Set(removed.filter(\.isObservation).map(\.observer.sessionID)) {
            advanceObserverLinkSetRevision(id)
        }
        let notice = notices.first { !$0.isMessagesPair }
        publish(.init(
            kind: .revoked, authorityRevision: revision, linkID: notice?.linkID, linkGeneration: notice?.generation,
            observerSessionID: notice?.observerSessionID, targetSessionID: notice?.targetSessionID,
            observerLinkSetRevision: notice.flatMap { observerLinkSetRevisions[$0.observerSessionID] },
            affectedEndpoints: affected, communicationOnly: notice == nil
        ))
        return notices
    }

    private func detach(
        _ linkIDs: Set<UUID>, reason: DomainAgentSessionLinkRevocationReason
    ) -> [DomainAgentSessionLinkRevocationNotice] {
        var notices: [DomainAgentSessionLinkRevocationNotice] = []
        var removedOutboundScopesByObserver: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
        var removedInboundScopesByTarget: [DomainAgentSessionLinkEndpointIdentity: Set<UUID>] = [:]
        let revokedAt = now()

        for linkID in linkIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let record = links[linkID] else { continue }
            record.revocationFence.revoke(removed: reason == .userRequested)
            links.removeValue(forKey: linkID)
            communication.remove(record.grant)
            let key = AuthorizationKey(observer: record.grant.observer, targetSessionID: record.grant.target.sessionID)
            authorizationLinks[key]?.remove(linkID)
            if authorizationLinks[key]?.isEmpty == true {
                authorizationLinks.removeValue(forKey: key)
            }
            let grant = record.grant
            outboundLinksByEndpoint[grant.observer]?.remove(linkID)
            if outboundLinksByEndpoint[grant.observer]?.isEmpty == true {
                outboundLinksByEndpoint.removeValue(forKey: grant.observer)
                activeObservers.remove(grant.observer)
            }
            if grant.isObservation, let scopeID = grant.sourceScopeID {
                if let change = outboundScopesByObserver[grant.observer]?[scopeID]?.remove(peerSessionID: grant.target.sessionID) {
                    #if DEBUG
                        if change.wasNonUnique {
                            test_scopedLinkBucketNonUniqueMutations += 1
                        }
                    #endif
                    if change.becameEmpty {
                        outboundScopesByObserver[grant.observer]?.removeValue(forKey: scopeID)
                        if outboundScopesByObserver[grant.observer]?.isEmpty == true {
                            outboundScopesByObserver.removeValue(forKey: grant.observer)
                        }
                        removedOutboundScopesByObserver[grant.observer, default: []].insert(scopeID)
                    } else if change.becameSingle, outboundFreshnessByObserver[grant.observer]?.allScopesConsented == false {
                        removedOutboundScopesByObserver[grant.observer, default: []].insert(scopeID)
                    }
                }
                if let change = inboundScopesByTarget[grant.target]?[scopeID]?.remove(peerSessionID: grant.observer.sessionID) {
                    #if DEBUG
                        if change.wasNonUnique {
                            test_scopedLinkBucketNonUniqueMutations += 1
                        }
                    #endif
                    if change.becameEmpty {
                        inboundScopesByTarget[grant.target]?.removeValue(forKey: scopeID)
                        if inboundScopesByTarget[grant.target]?.isEmpty == true {
                            inboundScopesByTarget.removeValue(forKey: grant.target)
                        }
                        removedInboundScopesByTarget[grant.target, default: []].insert(scopeID)
                    } else if change.becameSingle, inboundFreshnessByTarget[grant.target]?.allScopesConsented == false {
                        removedInboundScopesByTarget[grant.target, default: []].insert(scopeID)
                    }
                }
            }
            // Neutral evidence never receives a target name, even if another grant shares it.
            let targetDisplayName = grant.isObservation ? targets[grant.target.sessionID]?.snapshot.displayName : nil

            // Detach target observation once the last inbound link is gone.
            if grant.isObservation, var target = targets[grant.target.sessionID] {
                target.inboundLinkIDs.remove(linkID)
                if target.inboundLinkIDs.isEmpty {
                    targets.removeValue(forKey: grant.target.sessionID)
                } else {
                    targets[grant.target.sessionID] = target
                }
            }

            // Read cursors die with the record; uncommitted reservations and retained outcomes for
            // this generation are released here.
            releaseSendLedger(forLinkID: linkID, generation: grant.generation)
            let notice = DomainAgentSessionLinkRevocationNotice(
                linkID: grant.id,
                generation: grant.generation,
                observerSessionID: grant.observer.sessionID,
                targetSessionID: grant.target.sessionID,
                observerEndpoint: grant.observer,
                targetEndpoint: grant.target,
                targetDisplayName: targetDisplayName,
                observerDisplayName: nil,
                reason: reason,
                revokedAt: revokedAt, isMessagesPair: !grant.isObservation
            )
            notices.append(notice)
            guard grant.isObservation else { continue }
            recordRevocationNotice(notice, observer: grant.observer, target: grant.target)

            if let waiterID = record.activeWaiterID {
                resumeWaiter(waiterID, outcome: .revoked(notice), includeTargets: false)
            }
        }
        let currentRevision = scopeConsent?.publicationRevision ?? 0
        for (observer, removedScopes) in removedOutboundScopesByObserver {
            if outboundScopesByObserver[observer] == nil {
                syncOutboundFreshness(for: observer, at: revokedAt)
            } else if let cached = outboundFreshnessByObserver[observer],
                      cached.allScopesConsented,
                      cached.consentRevision == currentRevision,
                      cached.earliestExpiry.map({ $0 > revokedAt }) ?? true,
                      cached.earliestExpiryScopeID.map({ !removedScopes.contains($0) }) ?? true
            {
                continue
            } else {
                syncOutboundFreshness(for: observer, at: revokedAt)
            }
        }
        for (target, removedScopes) in removedInboundScopesByTarget {
            if inboundScopesByTarget[target] == nil {
                syncInboundFreshness(for: target, at: revokedAt)
            } else if let cached = inboundFreshnessByTarget[target],
                      cached.allScopesConsented,
                      cached.consentRevision == currentRevision,
                      cached.earliestExpiry.map({ $0 > revokedAt }) ?? true,
                      cached.earliestExpiryScopeID.map({ !removedScopes.contains($0) }) ?? true
            {
                continue
            } else {
                syncInboundFreshness(for: target, at: revokedAt)
            }
        }

        return notices
    }

    /// Revocation releases this generation's retained outcomes and cancels its uncommitted
    /// reservations.
    ///
    /// A committed-but-unsettled reservation is deliberately retained: its authorization commit fence
    /// already won the race against manual revocation, so it must still be allowed to settle exactly
    /// once. `completeSend` drops it immediately afterwards because nothing can replay it.
    private func releaseSendLedger(forLinkID linkID: UUID, generation: UInt64) {
        let doomed = sendLedger.filter { key, entry in
            key.linkID == linkID
                && key.linkGeneration == generation
                && (!entry.isCommitted || entry.isSettled)
        }.map(\.key)
        guard !doomed.isEmpty else { return }
        for key in doomed {
            sendLedger.removeValue(forKey: key)
        }
        let doomedSet = Set(doomed)
        sendLedgerOrder.removeAll { doomedSet.contains($0) }
    }

    /// Records one notice against both exact endpoint incarnations of the revoked grant.
    private func recordRevocationNotice(
        _ notice: DomainAgentSessionLinkRevocationNotice,
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) {
        for endpoint in [observer, target] {
            var notices = recentRevocationNotices[endpoint] ?? []
            notices.append(notice)
            if notices.count > Self.recentRevocationNoticesPerEndpoint {
                notices.removeFirst(notices.count - Self.recentRevocationNoticesPerEndpoint)
            }
            if recentRevocationNotices.updateValue(notices, forKey: endpoint) != nil {
                recentRevocationNoticeOrder.removeAll { $0 == endpoint }
            }
            recentRevocationNoticeOrder.append(endpoint)
        }
        while recentRevocationNoticeOrder.count > Self.recentRevocationNoticeEndpointLimit {
            let evicted = recentRevocationNoticeOrder.removeFirst()
            recentRevocationNotices.removeValue(forKey: evicted)
        }
    }

    package func clearRecentRevocationNotices(
        forEndpoint endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        guard recentRevocationNotices.removeValue(forKey: endpoint) != nil else { return }
        recentRevocationNoticeOrder.removeAll { $0 == endpoint }
    }

    // MARK: - Two-phase shutdown

    /// Phase one, called *before* `domainHost.drain`.
    ///
    /// New work is rejected and every parked wait resumes while its MCP invocation can still settle.
    /// Placing the only waiter wake after the host has cancelled its invocations would strand them.
    package func beginDrain() {
        guard !isDraining, !isShutDown else { return }
        isDraining = true
        communicationReadiness.markDrainingOrShutDown()
        pairReservations.removeAll()
        pendingReservations.removeAll()
        let revision = advanceAuthorityRevision()
        for waiterID in waiters.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            resumeWaiter(waiterID, outcome: .shuttingDown, includeTargets: false)
        }
        publish(DomainAgentSessionLinkChangeEvent(kind: .draining, authorityRevision: revision))
    }

    /// Phase two, called *after* host drain completes.
    ///
    /// Clears links, cursors, ledger, and subscribers, then advances the runtime generation so no
    /// previously issued lease or cursor can authorize anything.
    package func finishShutdown() {
        guard !isShutDown else { return }
        isDraining = true
        for waiterID in waiters.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            resumeWaiter(waiterID, outcome: .shuttingDown, includeTargets: false)
        }
        for record in links.values {
            record.revocationFence.revoke()
        }
        isShutDown = true
        localInputGenerations.removeAll()
        links.removeAll()
        activeObservers.removeAll()
        communication = .init()
        communicationReadiness.clearInventories()
        pairReservations.removeAll()
        authorizationLinks.removeAll()
        outboundLinksByEndpoint.removeAll()
        outboundScopesByObserver.removeAll()
        outboundFreshnessByObserver.removeAll()
        inboundScopesByTarget.removeAll()
        inboundFreshnessByTarget.removeAll()
        pendingReservations.removeAll()
        targets.removeAll()
        nextChangeSequenceBySession.removeAll()
        recentRevocationNotices.removeAll()
        recentRevocationNoticeOrder.removeAll()
        sendLedger.removeAll()
        sendLedgerOrder.removeAll()
        runtimeGenerationOffset &+= 1
        let revision = advanceAuthorityRevision()
        publish(DomainAgentSessionLinkChangeEvent(kind: .shutdown, authorityRevision: revision))
        for continuation in subscribers.values {
            continuation.finish()
        }
        subscribers.removeAll()
    }
}
