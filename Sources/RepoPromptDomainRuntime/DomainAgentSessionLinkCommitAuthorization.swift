import Foundation

/// One-way revocation fence owned by a single authority link record. It cannot grant authority.
/// The short, synchronous publication body and link revocation use the same lock, so an actor-hop
/// result can never authorize a publication that races behind an already committed revocation.
package final class DomainAgentSessionLinkRevocationFence: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true

    package init() {}

    package func revoke() {
        lock.withLock { live = false }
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
    package struct Sample: Sendable {
        let owner: DomainAgentSessionCommunicationReadiness
        let sequence: UInt64
        let changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]
    }

    private let lock = NSLock()
    private var sequence: UInt64 = 0
    /// Share the index's ordered keys (copy-on-write), not grants or a second peer graph.
    /// Only one binding per session can be visible. A loss vetoes the caller and every
    /// inventory containing it, even when the affected row is outside the requested page.
    private struct Inventory {
        var peers: [UUID] = []
        var loss: UInt64?
        var withdrawnPeers = 0
    }

    private var inventories: [UUID: Inventory] = [:]
    #if DEBUG
        private var visits = 0
        var test_inventoryVisits: Int { lock.withLock { visits } }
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
        lock.withLock { inventories.removeAll() }
    }

    package func sample(_ changes: [UUID: DomainAgentSessionLinkEndpointIdentity?]) -> Sample {
        lock.withLock {
            sequence &+= 1
            for (id, endpoint) in changes where endpoint == nil {
                if self[id].loss == nil {
                    for peer in self[id].peers { self[peer].withdrawnPeers += 1 }
                }
                self[id].loss = sequence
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
                for peer in self[id].peers { self[peer].withdrawnPeers -= 1 }
                self[id].loss = nil
            }
        }
    }

    func permitsPage(_ caller: UUID) -> Bool {
        lock.withLock {
            let inventory = self[caller]
            return inventory.loss == nil && inventory.withdrawnPeers == 0
        }
    }

    func permitsPair(_ first: UUID, _ second: UUID) -> Bool {
        lock.withLock { self[first].loss == nil && self[second].loss == nil }
    }

    fileprivate func withReadyPair<T>(_ first: UUID, _ second: UUID, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard self[first].loss == nil, self[second].loss == nil else { throw DomainAgentSessionLinkError.linkRevoked }
            return try body()
        }
    }
}

/// Exact, occurrence-local communication evidence. Adding another proof does not
/// replace this one. Losing the original grant or the eligible binding withdraws it.
package struct DomainAgentSessionCommunicationProof: Sendable {
    package enum Direction: Sendable { case recipient, pair, sender }
    package let sender: DomainAgentSessionLinkEndpointIdentity
    package let recipient: DomainAgentSessionLinkEndpointIdentity
    package let direction: Direction
    package let reference: DomainAgentSessionLinkReference
    package let sourceScopeID: UUID?
    let readiness: DomainAgentSessionCommunicationReadiness
    let membership: DomainAgentSessionLinkRevocationFence
    let fence: DomainAgentSessionLinkRevocationFence
    let consent: DomainDelegationScopeLinkConsent?
    let now: @Sendable () -> Date

    /// Bounded local mutation only. The nonrecursive readiness lock is held throughout:
    /// never mutate readiness inputs (including via didSet) or emit a readiness signal here.
    /// Do not call the authority, reenter a grant fence or perform I/O.
    package func withLiveProof<T>(_ body: () -> T) throws -> T {
        try readiness.withReadyPair(sender.sessionID, recipient.sessionID) {
            try membership.withLiveLink {
                try fence.withLiveLink {
                    guard let sourceScopeID else { return body() }
                    let holder = direction == .recipient ? recipient : sender
                    let subject = direction == .recipient ? sender : recipient
                    guard let value = consent?.withPermittedLink(
                        scopeID: sourceScopeID, observer: holder.sessionID, target: subject.sessionID, at: now(), body
                    ) else { throw DomainAgentSessionLinkError.linkRevoked }
                    return value
                }
            }
        }
    }
}

/// Veto only for an already selected inverse message. Does not authorize a monitor operation.
package struct DomainOverseerMessageWithdrawal {
    private let grant: DomainAgentSessionLinkGrant
    private let fence: DomainAgentSessionLinkRevocationFence
    private let consent: DomainDelegationScopeLinkConsent?
    private let now: @Sendable () -> Date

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
        guard grant.id == reference.linkID, grant.generation == reference.generation,
              grant.observer == observer, grant.target == source else { return false }
        return (try? fence.withLiveLink {
            try grant.checkSourceConsent(consent, now: now)
            return true
        }) == true
    }
}

/// Authority-issued proof for synchronous publication after asynchronous preparation. The owning
/// actor alone issues it after validating the exact lease; its link-record fence is never reused
/// for a successor grant. Consent and capability elevation remain live inputs, not cached Bools.
package struct DomainAgentSessionLinkCommitAuthorization {
    package let lease: DomainAgentSessionLinkLease
    private let fence: DomainAgentSessionLinkRevocationFence
    private let grant: DomainAgentSessionLinkGrant
    private let consent: DomainDelegationScopeLinkConsent?
    private let elevation: DomainAgentSessionLinkCapabilityElevation?
    private let now: @Sendable () -> Date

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

    /// The body must be bounded, synchronous, and must not call back into link authority.
    package func withAuthorization<T>(_ body: () throws -> T) throws -> T {
        try fence.withLiveLink {
            try grant.checkSourceConsent(consent, now: now)
            guard grant.isObservation, grant.capabilities.contains(lease.capability)
                || (lease.elevationID != nil && elevation?.token(for: grant.observer.sessionID) == lease.elevationID)
            else {
                throw DomainAgentSessionLinkError.capabilityDenied
            }
            return try body()
        }
    }
}
