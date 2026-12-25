import Foundation

/// One-way revocation fence owned by a single authority link record. It cannot grant authority.
/// The short, synchronous publication body and link revocation use the same lock, so an actor-hop
/// result can never authorize a publication that races behind an already committed revocation.
package final class DomainAgentSessionLinkRevocationFence: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    private var removed = false

    package init() {}

    /// `removed` marks a link somebody took away, as opposed to one that ended with its window.
    package func revoke(removed: Bool = false) {
        lock.withLock {
            live = false
            self.removed = removed
        }
    }

    fileprivate var wasRemoved: Bool {
        lock.withLock { removed }
    }

    fileprivate func withLiveLink<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard live else { throw DomainAgentSessionLinkError.linkRevoked }
            return try body()
        }
    }
}

/// A request-local sample of exact outbound grants. The caller must supply only a bounded,
/// synchronous local mutation, with no publication, persistence, or call back into authority.
package struct DomainAgentSessionLinkOutboundCommit {
    let records: [(DomainAgentSessionLinkGrant, DomainAgentSessionLinkRevocationFence)]
    let scopeConsent: DomainDelegationScopeLinkConsent?
    let now: @Sendable () -> Date

    package func withLiveGrant<T>(_ mutate: () -> T) -> T? {
        for (grant, fence) in records {
            let result = try? fence.withLiveLink {
                guard let scopeID = grant.sourceScopeID else { return mutate() }
                return scopeConsent?.withPermittedLink(
                    scopeID: scopeID, observer: grant.observer.sessionID,
                    target: grant.target.sessionID, at: now(), mutate
                )
            }
            if let result { return result }
        }
        return nil
    }
}

private extension DomainAgentSessionLinkGrant {
    func checkSourceConsent(_ consent: DomainDelegationScopeLinkConsent?, now: @Sendable () -> Date) throws {
        guard let sourceScopeID else { return }
        guard consent?.permits(scopeID: sourceScopeID, observer: observer.sessionID, target: target.sessionID, at: now()) == true else {
            throw DomainAgentSessionLinkError.linkRevoked
        }
    }
}

/// Synchronous veto, never a source of eligibility. A negative sample must fence both
/// directions before the host can yield (or turn Computer Use off in the same turn).
/// Only the authority can acknowledge a loss, after retiring the old membership fences.
package final class DomainAgentSessionCommunicationReadiness: @unchecked Sendable {
    package struct Sample {
        let owner: DomainAgentSessionCommunicationReadiness
        let sequence: UInt64
        let changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]

        package func containsSessionID(_ id: UUID) -> Bool {
            changes.keys.contains(id)
        }
    }

    private let lock = NSLock()
    private var sequence: UInt64 = 0
    private var isShutDownOrDraining = false
    /// Share the index's ordered keys (copy-on-write), not grants or a second peer graph.
    /// Only one binding per session can be visible. A loss vetoes the caller and every
    /// inventory containing it, even when the affected row is outside the requested page.
    private struct Inventory {
        var peers: [UUID] = []
        var loss: UInt64?
        var withdrawnPeers = 0
    }

    private struct Freshness {
        var oldestRevision: UInt64?
        var earliestExpiry: Date?
    }

    private var inventories: [UUID: Inventory] = [:]
    private var communicationRevisions: [DomainAgentSessionLinkEndpointIdentity: UInt64] = [:]
    private var outboundLinkSetRevisions: [UUID: UInt64] = [:]
    private var communicationFreshness: [DomainAgentSessionLinkEndpointIdentity: Freshness] = [:]
    private var outboundFreshness: [DomainAgentSessionLinkEndpointIdentity: Freshness] = [:]
    #if DEBUG
        private var visits = 0
        var test_inventoryVisits: Int {
            lock.withLock { visits }
        }
    #endif

    private subscript(id: UUID) -> Inventory {
        get {
            #if DEBUG
                visits += 1
            #endif
            return inventories[id] ?? Inventory()
        }
        set {
            let empty = newValue.peers.isEmpty && newValue.loss == nil && newValue.withdrawnPeers == 0
            inventories[id] = empty ? nil : newValue
        }
    }

    func markDrainingOrShutDown() {
        lock.withLock { isShutDownOrDraining = true }
    }

    func recordCommunicationState(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        revision: UInt64,
        oldestConsentRevision: UInt64?,
        earliestExpiry: Date?
    ) {
        lock.withLock {
            communicationRevisions[endpoint] = revision
            if oldestConsentRevision == nil, earliestExpiry == nil {
                communicationFreshness.removeValue(forKey: endpoint)
            } else {
                communicationFreshness[endpoint] = Freshness(
                    oldestRevision: oldestConsentRevision,
                    earliestExpiry: earliestExpiry
                )
            }
        }
    }

    func recordOutboundLinkSetRevision(_ revision: UInt64, for sessionID: UUID) {
        lock.withLock {
            outboundLinkSetRevisions[sessionID] = revision
        }
    }

    func recordOutboundFreshness(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        oldestConsentRevision: UInt64?,
        earliestExpiry: Date?
    ) {
        lock.withLock {
            if oldestConsentRevision == nil, earliestExpiry == nil {
                outboundFreshness.removeValue(forKey: endpoint)
            } else {
                outboundFreshness[endpoint] = Freshness(
                    oldestRevision: oldestConsentRevision,
                    earliestExpiry: earliestExpiry
                )
            }
        }
    }

    /// Publish the index delta atomically with respect to sampling. Edges added or
    /// removed during a pending withdrawal must inherit or shed that veto too.
    func updatePeers(_ changes: [(DomainAgentSessionLinkPairKey, Int)], keys: (UUID) -> [UUID]) {
        guard !changes.isEmpty else { return }
        lock.withLock {
            for (pair, delta) in changes {
                let a = pair.lowID, b = pair.highID
                self[a].peers = keys(a)
                self[b].peers = keys(b)
                if self[a].loss != nil { self[b].withdrawnPeers += delta }
                if self[b].loss != nil { self[a].withdrawnPeers += delta }
            }
        }
    }

    func clearInventories() {
        lock.withLock {
            isShutDownOrDraining = true
            inventories.removeAll()
            communicationRevisions.removeAll()
            outboundLinkSetRevisions.removeAll()
            communicationFreshness.removeAll()
            outboundFreshness.removeAll()
        }
    }

    package func sample(_ changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]) -> Sample {
        lock.withLock {
            sequence &+= 1
            for (id, endpoint) in changes where endpoint == nil {
                if self[id].loss == nil {
                    for peer in self[id].peers {
                        self[peer].withdrawnPeers += 1
                    }
                }
                self[id].loss = sequence
            }
            return Sample(owner: self, sequence: sequence, changes: changes)
        }
    }

    /// Synchronously fences every live communication inventory from any thread when the
    /// communication tool is withdrawn, avoiding main-actor assumption inside Combine sinks.
    package func sampleAllWithdrawn() -> Sample {
        lock.withLock {
            sequence &+= 1
            var changes: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
            for id in Array(inventories.keys) {
                if self[id].loss == nil {
                    for peer in self[id].peers {
                        self[peer].withdrawnPeers += 1
                    }
                }
                self[id].loss = sequence
                changes[id] = nil
            }
            return Sample(owner: self, sequence: sequence, changes: changes)
        }
    }

    /// A positive sample can overtake the negative one. Inherit the withdrawal exactly
    /// once, even when several recoveries were sampled before the first acknowledgment.
    func withdrawals(for sample: Sample) -> Set<UUID> {
        lock.withLock {
            Set(sample.changes.keys.filter { id in
                guard let loss = self[id].loss else { return false }
                return loss <= sample.sequence
            })
        }
    }

    func acknowledge(_ ids: Set<UUID>, through sample: Sample) {
        lock.withLock {
            for id in ids {
                guard let loss = self[id].loss, loss <= sample.sequence else { continue }
                for peer in self[id].peers {
                    self[peer].withdrawnPeers -= 1
                }
                self[id].loss = nil
            }
        }
    }

    package func permitsPage(_ caller: UUID) -> Bool {
        lock.withLock {
            guard !isShutDownOrDraining else { return false }
            let inventory = self[caller]
            return inventory.loss == nil && inventory.withdrawnPeers == 0
        }
    }

    func permitsPair(_ first: UUID, _ second: UUID) -> Bool {
        lock.withLock { !isShutDownOrDraining && self[first].loss == nil && self[second].loss == nil }
    }

    fileprivate struct ReadyMembershipCheck {
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let expectedCommunicationRevision: UInt64?
        let expectedOutboundLinkSetRevision: UInt64?
        let requiresConnections: Bool
        let requiresOutbound: Bool
        let now: @Sendable () -> Date
    }

    fileprivate func withReadyPair<T>(_ first: UUID, _ second: UUID, _ body: () throws -> T) throws -> T {
        try withReadyState(pages: [], pairs: [(first, second)], membershipChecks: []) { _ in
            try body()
        }
    }

    /// Acquires the readiness lock once for all required page, pair, revision, and freshness checks.
    /// Body must be bounded and synchronous with no readiness mutations or authority calls.
    fileprivate func withReadyState<T>(
        pages: [UUID],
        pairs: [(UUID, UUID)],
        membershipChecks: [ReadyMembershipCheck],
        _ body: ([UInt64]) throws -> T
    ) throws -> T {
        try lock.withLock {
            guard !isShutDownOrDraining else {
                throw DomainAgentSessionLinkError.linkRevoked
            }
            for page in pages {
                let inventory = self[page]
                guard inventory.loss == nil, inventory.withdrawnPeers == 0 else {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
            }
            for (first, second) in pairs {
                guard self[first].loss == nil, self[second].loss == nil else {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
            }
            var requiredConsentRevisions: [UInt64] = []
            for check in membershipChecks {
                if let expectedComm = check.expectedCommunicationRevision,
                   (communicationRevisions[check.endpoint] ?? 0) != expectedComm
                {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
                if let expectedOutbound = check.expectedOutboundLinkSetRevision,
                   (outboundLinkSetRevisions[check.endpoint.sessionID] ?? 0) != expectedOutbound
                {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
                if check.requiresConnections, let freshness = communicationFreshness[check.endpoint] {
                    if let deadline = freshness.earliestExpiry, deadline <= check.now() {
                        throw DomainAgentSessionLinkError.linkRevoked
                    }
                    if let stamp = freshness.oldestRevision {
                        requiredConsentRevisions.append(stamp)
                    }
                }
                if check.requiresOutbound, let freshness = outboundFreshness[check.endpoint] {
                    if let deadline = freshness.earliestExpiry, deadline <= check.now() {
                        throw DomainAgentSessionLinkError.linkRevoked
                    }
                    if let stamp = freshness.oldestRevision {
                        requiredConsentRevisions.append(stamp)
                    }
                }
            }
            return try body(requiredConsentRevisions)
        }
    }
}

/// Exact, occurrence-local communication evidence. Adding another proof does not
/// replace this one. Losing the original grant or the eligible binding withdraws it.
package struct DomainAgentSessionCommunicationProof {
    package enum Direction: String, Codable, Hashable { case recipient, pair, sender }
    package let sender: DomainAgentSessionLinkEndpointIdentity
    package let recipient: DomainAgentSessionLinkEndpointIdentity
    package let direction: Direction
    package let reference: DomainAgentSessionLinkReference
    /// All currently live communication references for this exact pair (excluding blocked restored
    /// references) so pending-slot checks never drop a still-live message when a reciprocal link
    /// changes which reference is preferred for new sends.
    package let pairReferences: Set<DomainAgentSessionLinkReference>
    package let sourceScopeID: UUID?
    package let membershipGeneration: UInt64
    package let communicationRevision: UInt64
    let readiness: DomainAgentSessionCommunicationReadiness
    let pairKey: DomainAgentSessionLinkPairKey
    let membership: DomainAgentSessionLinkRevocationFence
    let fence: DomainAgentSessionLinkRevocationFence
    let consent: DomainDelegationScopeLinkConsent?
    let now: @Sendable () -> Date

    /// Bounded local mutation only. The nonrecursive readiness lock is held throughout:
    /// never mutate readiness inputs (including via didSet) or emit a readiness signal here.
    /// Do not call the authority, reenter a grant fence or perform I/O.
    package func withLiveProof<T>(_ body: () throws -> T) throws -> T {
        try readiness.withReadyPair(sender.sessionID, recipient.sessionID) {
            try membership.withLiveLink {
                try fence.withLiveLink {
                    guard let sourceScopeID else { return try body() }
                    let holder = direction == .recipient ? recipient : sender
                    let subject = direction == .recipient ? sender : recipient
                    guard let value = try consent?.withPermittedLinks(
                        [(scopeID: sourceScopeID, observer: holder.sessionID, target: subject.sessionID)],
                        at: now(),
                        body
                    ) else { throw DomainAgentSessionLinkError.linkRevoked }
                    return value
                }
            }
        }
    }

    fileprivate var consentCheck: (scopeID: UUID, observer: UUID, target: UUID)? {
        guard let sourceScopeID else { return nil }
        let holder = direction == .recipient ? recipient : sender
        let subject = direction == .recipient ? sender : recipient
        return (scopeID: sourceScopeID, observer: holder.sessionID, target: subject.sessionID)
    }
}

/// Veto only for an already selected inverse message. Does not authorize a monitor operation.
package struct DomainOverseerMessageWithdrawal {
    fileprivate let grant: DomainAgentSessionLinkGrant
    fileprivate let fence: DomainAgentSessionLinkRevocationFence
    fileprivate let consent: DomainDelegationScopeLinkConsent?
    fileprivate let now: @Sendable () -> Date

    init(
        grant: DomainAgentSessionLinkGrant, fence: DomainAgentSessionLinkRevocationFence,
        consent: DomainDelegationScopeLinkConsent?, now: @escaping @Sendable () -> Date
    ) {
        self.grant = grant
        self.fence = fence
        self.consent = consent
        self.now = now
    }

    package func messageStillLive(
        reference: DomainAgentSessionLinkReference,
        observer: DomainAgentSessionLinkEndpointIdentity,
        source: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        (try? withLiveMessage(reference: reference, observer: observer, source: source) { true }) == true
    }

    package func withLiveMessage<T>(
        reference: DomainAgentSessionLinkReference,
        observer: DomainAgentSessionLinkEndpointIdentity,
        source: DomainAgentSessionLinkEndpointIdentity,
        _ body: () throws -> T
    ) throws -> T {
        guard grant.id == reference.linkID, grant.generation == reference.generation,
              grant.observer == observer, grant.target == source
        else {
            throw DomainAgentSessionLinkError.linkRevoked
        }
        return try fence.withLiveLink {
            guard let scopeID = grant.sourceScopeID else { return try body() }
            guard let value = try consent?.withPermittedLinks(
                [(scopeID: scopeID, observer: grant.observer.sessionID, target: grant.target.sessionID)],
                at: now(),
                body
            ) else { throw DomainAgentSessionLinkError.linkRevoked }
            return value
        }
    }
}

/// Message delivery proof for synchronous handoff: either bidirectional communication proof
/// (`op=message`) or observation-only inverse withdrawal (`op=message_overseer`, including
/// restricted legacy observation grants excluded from peer communication).
package enum DomainAgentSessionLinkMessageProof {
    case communication(DomainAgentSessionCommunicationProof)
    case overseer(DomainOverseerMessageWithdrawal)

    package func matches(
        reference: DomainAgentSessionLinkReference,
        recipient: DomainAgentSessionLinkEndpointIdentity,
        source: DomainAgentSessionLinkEndpointIdentity,
        direction: DomainAgentSessionCommunicationProof.Direction?,
        membershipGeneration: UInt64? = nil
    ) -> Bool {
        switch self {
        case let .communication(proof):
            proof.reference == reference
                && proof.recipient == recipient
                && proof.sender == source
                && (direction == nil || proof.direction == direction)
                && (membershipGeneration == nil || proof.membershipGeneration == membershipGeneration)
        case let .overseer(withdrawal):
            withdrawal.grant.reference == reference
                && withdrawal.grant.observer == recipient
                && withdrawal.grant.target == source
                && (direction == nil || direction == .recipient)
        }
    }
}

/// Authority-issued synchronous handoff proof for rendered membership (both outbound oversight
/// and communication connections, including zero-row budget-constrained inventories).
/// Captures the endpoint's dual-revision and scope-freshness gates, each rendered peer's
/// membership fence, each rendered peer/outbound grant fence, and scoped grant consents.
package struct DomainAgentSessionLinkMembershipProof {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let communicationRevision: UInt64
    package let outboundLinkSetRevision: UInt64
    package let requiresConnections: Bool
    package let requiresOutbound: Bool
    package let renderedPeerSessionIDs: [UUID]
    package let renderedOutboundReferences: [DomainAgentSessionLinkReference]
    fileprivate let checksOutboundRevision: Bool
    fileprivate let readiness: DomainAgentSessionCommunicationReadiness
    fileprivate let membershipFences: [(pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)]
    fileprivate let grantFences: [(linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)]
    fileprivate let consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)]
    fileprivate let pinnedOutboundConsentRevision: UInt64?
    fileprivate let pinnedOutboundEarliestExpiry: Date?
    fileprivate let pinnedCommunicationConsentRevision: UInt64?
    fileprivate let pinnedCommunicationEarliestExpiry: Date?
    fileprivate let consent: DomainDelegationScopeLinkConsent?
    fileprivate let now: @Sendable () -> Date

    init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        communicationRevision: UInt64,
        outboundLinkSetRevision: UInt64 = 0,
        checksOutboundRevision: Bool = true,
        requiresConnections: Bool = true,
        requiresOutbound: Bool = false,
        renderedPeerSessionIDs: [UUID],
        renderedOutboundReferences: [DomainAgentSessionLinkReference] = [],
        readiness: DomainAgentSessionCommunicationReadiness,
        membershipFences: [(pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)],
        grantFences: [(linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)],
        consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)],
        pinnedOutboundConsentRevision: UInt64? = nil,
        pinnedOutboundEarliestExpiry: Date? = nil,
        pinnedCommunicationConsentRevision: UInt64? = nil,
        pinnedCommunicationEarliestExpiry: Date? = nil,
        consent: DomainDelegationScopeLinkConsent?,
        now: @escaping @Sendable () -> Date
    ) {
        self.endpoint = endpoint
        self.communicationRevision = communicationRevision
        self.outboundLinkSetRevision = outboundLinkSetRevision
        self.checksOutboundRevision = checksOutboundRevision
        self.requiresConnections = requiresConnections
        self.requiresOutbound = requiresOutbound
        self.renderedPeerSessionIDs = renderedPeerSessionIDs
        self.renderedOutboundReferences = renderedOutboundReferences
        self.readiness = readiness
        self.membershipFences = membershipFences
        self.grantFences = grantFences
        self.consentChecks = consentChecks
        self.pinnedOutboundConsentRevision = pinnedOutboundConsentRevision
        self.pinnedOutboundEarliestExpiry = pinnedOutboundEarliestExpiry
        self.pinnedCommunicationConsentRevision = pinnedCommunicationConsentRevision
        self.pinnedCommunicationEarliestExpiry = pinnedCommunicationEarliestExpiry
        self.consent = consent
        self.now = now
    }
}

/// Authority-issued synchronous response fence for `list view=peers`.
/// Revalidates readiness, exact `communicationRevision`, off-page scoped consent freshness,
/// and every rendered page row's membership/grant fences before returning the page.
package struct DomainAgentSessionLinkPeerPageProof {
    fileprivate let membershipProof: DomainAgentSessionLinkMembershipProof

    init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        communicationRevision: UInt64,
        renderedPeerSessionIDs: [UUID],
        readiness: DomainAgentSessionCommunicationReadiness,
        membershipFences: [(pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)],
        grantFences: [(linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)],
        consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)],
        pinnedCommunicationConsentRevision: UInt64? = nil,
        pinnedCommunicationEarliestExpiry: Date? = nil,
        consent: DomainDelegationScopeLinkConsent?,
        now: @escaping @Sendable () -> Date
    ) {
        membershipProof = DomainAgentSessionLinkMembershipProof(
            endpoint: endpoint,
            communicationRevision: communicationRevision,
            outboundLinkSetRevision: 0,
            checksOutboundRevision: false,
            requiresConnections: true,
            requiresOutbound: false,
            renderedPeerSessionIDs: renderedPeerSessionIDs,
            renderedOutboundReferences: [],
            readiness: readiness,
            membershipFences: membershipFences,
            grantFences: grantFences,
            consentChecks: consentChecks,
            pinnedCommunicationConsentRevision: pinnedCommunicationConsentRevision,
            pinnedCommunicationEarliestExpiry: pinnedCommunicationEarliestExpiry,
            consent: consent,
            now: now
        )
    }

    package func withValidatedPage<T>(_ body: () throws -> T) throws -> T {
        try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: membershipProof, body)
    }
}

/// Authority-issued proof for synchronous publication after asynchronous preparation. The owning
/// actor alone issues it after validating the exact lease; its link-record fence is never reused
/// for a successor grant. Consent and capability elevation remain live inputs, not cached Bools.
package struct DomainAgentSessionLinkCommitAuthorization {
    package let lease: DomainAgentSessionLinkLease
    fileprivate let fence: DomainAgentSessionLinkRevocationFence
    fileprivate let grant: DomainAgentSessionLinkGrant
    fileprivate let consent: DomainDelegationScopeLinkConsent?
    fileprivate let elevation: DomainAgentSessionLinkCapabilityElevation?
    fileprivate let now: @Sendable () -> Date

    package init(
        lease: DomainAgentSessionLinkLease,
        fence: DomainAgentSessionLinkRevocationFence,
        grant: DomainAgentSessionLinkGrant,
        consent: DomainDelegationScopeLinkConsent?,
        elevation: DomainAgentSessionLinkCapabilityElevation?,
        now: @escaping @Sendable () -> Date
    ) {
        self.lease = lease
        self.fence = fence
        self.grant = grant
        self.consent = consent
        self.elevation = elevation
        self.now = now
    }

    /// Whether the link was explicitly removed. Stays `false` when its window merely closed.
    package var linkWasRemoved: Bool {
        fence.wasRemoved
    }

    /// The body must be bounded, synchronous, and must not call back into link authority.
    package func withAuthorization<T>(_ body: () throws -> T) throws -> T {
        try DomainAgentSessionLinkHandoffProof.withValidatedProofs(commitAuthorizations: [self], body)
    }
}

/// Synchronously revalidates a combined set of message, membership, Read, and Manage proofs at the
/// final local handoff boundary. Acquires locks strictly in global nonrecursive order:
/// readiness -> deduplicated membership fences (pair order) -> deduplicated grant fences (linkID order)
/// -> shared consent -> shared elevation -> bounded local body.
package enum DomainAgentSessionLinkHandoffProof {
    package static func withValidatedProofs<T>(
        message: DomainAgentSessionLinkMessageProof? = nil,
        membership: DomainAgentSessionLinkMembershipProof? = nil,
        commitAuthorizations: [DomainAgentSessionLinkCommitAuthorization] = [],
        _ body: () throws -> T
    ) throws -> T {
        var readinessOwner: DomainAgentSessionCommunicationReadiness?
        var readinessPages: [UUID] = []
        var readinessPairs: [(UUID, UUID)] = []
        var readinessMembershipChecks: [DomainAgentSessionCommunicationReadiness.ReadyMembershipCheck] = []

        var membershipFencesByID: [ObjectIdentifier: (pair: DomainAgentSessionLinkPairKey, fence: DomainAgentSessionLinkRevocationFence)] = [:]
        var grantFencesByID: [ObjectIdentifier: (linkID: UUID, fence: DomainAgentSessionLinkRevocationFence)] = [:]

        var consentOwner: DomainDelegationScopeLinkConsent?
        var consentChecks: [(scopeID: UUID, observer: UUID, target: UUID)] = []
        var pinnedConsentRevisions: [UInt64] = []
        var clock: (@Sendable () -> Date)?

        var elevationOwner: DomainAgentSessionLinkCapabilityElevation?
        var elevationChecks: [(observer: UUID, elevationID: UUID)] = []

        if let membership {
            let validationNow = membership.now()
            if let deadline = membership.pinnedOutboundEarliestExpiry, deadline <= validationNow {
                throw DomainAgentSessionLinkError.linkRevoked
            }
            if let deadline = membership.pinnedCommunicationEarliestExpiry, deadline <= validationNow {
                throw DomainAgentSessionLinkError.linkRevoked
            }
            if let rev = membership.pinnedOutboundConsentRevision {
                guard membership.consent != nil else { throw DomainAgentSessionLinkError.linkRevoked }
                pinnedConsentRevisions.append(rev)
            }
            if let rev = membership.pinnedCommunicationConsentRevision {
                guard membership.consent != nil else { throw DomainAgentSessionLinkError.linkRevoked }
                pinnedConsentRevisions.append(rev)
            }
            readinessOwner = membership.readiness
            if membership.requiresConnections {
                readinessPages.append(membership.endpoint.sessionID)
            }
            readinessMembershipChecks.append(.init(
                endpoint: membership.endpoint,
                expectedCommunicationRevision: membership.communicationRevision,
                expectedOutboundLinkSetRevision: membership.checksOutboundRevision ? membership.outboundLinkSetRevision : nil,
                requiresConnections: membership.requiresConnections,
                requiresOutbound: membership.requiresOutbound,
                now: membership.now
            ))
            for item in membership.membershipFences {
                membershipFencesByID[ObjectIdentifier(item.fence)] = item
            }
            for item in membership.grantFences {
                grantFencesByID[ObjectIdentifier(item.fence)] = item
            }
            if let owner = membership.consent {
                consentOwner = owner
                clock = membership.now
            }
            if !membership.consentChecks.isEmpty {
                guard let owner = membership.consent else { throw DomainAgentSessionLinkError.linkRevoked }
                consentOwner = owner
                clock = membership.now
                consentChecks.append(contentsOf: membership.consentChecks)
            }
        }

        if let message {
            switch message {
            case let .communication(proof):
                if let existing = readinessOwner, existing !== proof.readiness {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
                readinessOwner = proof.readiness
                readinessPairs.append((proof.sender.sessionID, proof.recipient.sessionID))
                membershipFencesByID[ObjectIdentifier(proof.membership)] = (proof.pairKey, proof.membership)
                grantFencesByID[ObjectIdentifier(proof.fence)] = (proof.reference.linkID, proof.fence)
                if let check = proof.consentCheck {
                    guard let owner = proof.consent else { throw DomainAgentSessionLinkError.linkRevoked }
                    if let existing = consentOwner, existing !== owner {
                        throw DomainAgentSessionLinkError.linkRevoked
                    }
                    consentOwner = owner
                    clock = clock ?? proof.now
                    consentChecks.append(check)
                }
            case let .overseer(withdrawal):
                grantFencesByID[ObjectIdentifier(withdrawal.fence)] = (withdrawal.grant.id, withdrawal.fence)
                if let scopeID = withdrawal.grant.sourceScopeID {
                    guard let owner = withdrawal.consent else { throw DomainAgentSessionLinkError.linkRevoked }
                    if let existing = consentOwner, existing !== owner {
                        throw DomainAgentSessionLinkError.linkRevoked
                    }
                    consentOwner = owner
                    clock = clock ?? withdrawal.now
                    consentChecks.append((scopeID: scopeID, observer: withdrawal.grant.observer.sessionID, target: withdrawal.grant.target.sessionID))
                }
            }
        }

        for authorization in commitAuthorizations {
            guard authorization.grant.isObservation else {
                throw DomainAgentSessionLinkError.capabilityDenied
            }
            grantFencesByID[ObjectIdentifier(authorization.fence)] = (authorization.grant.id, authorization.fence)
            if let scopeID = authorization.grant.sourceScopeID {
                guard let owner = authorization.consent else { throw DomainAgentSessionLinkError.linkRevoked }
                if let existing = consentOwner, existing !== owner {
                    throw DomainAgentSessionLinkError.linkRevoked
                }
                consentOwner = owner
                clock = clock ?? authorization.now
                consentChecks.append((scopeID: scopeID, observer: authorization.grant.observer.sessionID, target: authorization.grant.target.sessionID))
            }
            if !authorization.grant.capabilities.contains(authorization.lease.capability) {
                guard let elevationID = authorization.lease.elevationID, let owner = authorization.elevation else {
                    throw DomainAgentSessionLinkError.capabilityDenied
                }
                if let existing = elevationOwner, existing !== owner {
                    throw DomainAgentSessionLinkError.capabilityDenied
                }
                elevationOwner = owner
                elevationChecks.append((observer: authorization.grant.observer.sessionID, elevationID: elevationID))
            }
        }

        let orderedMembershipFences = membershipFencesByID.values.sorted { lhs, rhs in
            if lhs.pair.lowID.uuidString != rhs.pair.lowID.uuidString {
                return lhs.pair.lowID.uuidString < rhs.pair.lowID.uuidString
            }
            if lhs.pair.highID.uuidString != rhs.pair.highID.uuidString {
                return lhs.pair.highID.uuidString < rhs.pair.highID.uuidString
            }
            return ObjectIdentifier(lhs.fence) < ObjectIdentifier(rhs.fence)
        }.map(\.fence)

        let orderedGrantFences = grantFencesByID.values.sorted { lhs, rhs in
            if lhs.linkID.uuidString != rhs.linkID.uuidString {
                return lhs.linkID.uuidString < rhs.linkID.uuidString
            }
            return ObjectIdentifier(lhs.fence) < ObjectIdentifier(rhs.fence)
        }.map(\.fence)

        let orderedFences = orderedMembershipFences + orderedGrantFences

        func runUnderConsentAndElevation(requiredConsentRevisions: [UInt64]) throws -> T {
            func runUnderElevation() throws -> T {
                guard !elevationChecks.isEmpty else { return try body() }
                guard let elevationOwner else { throw DomainAgentSessionLinkError.capabilityDenied }
                guard let value = try elevationOwner.withVerifiedElevations(elevationChecks, body) else {
                    throw DomainAgentSessionLinkError.capabilityDenied
                }
                return value
            }
            let allRequiredConsentRevisions = pinnedConsentRevisions + requiredConsentRevisions
            guard !consentChecks.isEmpty || !allRequiredConsentRevisions.isEmpty else { return try runUnderElevation() }
            guard let consentOwner, let clock else { throw DomainAgentSessionLinkError.linkRevoked }
            guard let value = try consentOwner.withPermittedLinks(
                consentChecks,
                requiredPublicationRevisions: allRequiredConsentRevisions,
                at: clock(),
                runUnderElevation
            ) else {
                throw DomainAgentSessionLinkError.linkRevoked
            }
            return value
        }

        func runUnderFences(index: Int, requiredConsentRevisions: [UInt64]) throws -> T {
            guard index < orderedFences.count else {
                return try runUnderConsentAndElevation(requiredConsentRevisions: requiredConsentRevisions)
            }
            return try orderedFences[index].withLiveLink {
                try runUnderFences(index: index + 1, requiredConsentRevisions: requiredConsentRevisions)
            }
        }

        if let readinessOwner {
            return try readinessOwner.withReadyState(
                pages: readinessPages,
                pairs: readinessPairs,
                membershipChecks: readinessMembershipChecks
            ) { requiredConsentRevisions in
                try runUnderFences(index: 0, requiredConsentRevisions: requiredConsentRevisions)
            }
        }
        return try runUnderFences(index: 0, requiredConsentRevisions: [])
    }
}
