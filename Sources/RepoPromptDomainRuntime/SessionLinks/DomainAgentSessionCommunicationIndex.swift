import Foundation

package struct DomainAgentSessionCommunicationPage: Equatable {
    package struct Peer: Equatable {
        package let endpoint: DomainAgentSessionLinkEndpointIdentity
        package let yourLevel: DomainAgentSessionLinkLevel
        package let peerLevel: DomainAgentSessionLinkLevel
    }

    package let communicationRevision: UInt64
    package let eligiblePeerCount: Int
    package let items: [Peer]
}

/// Derived indexes only. The link records, including neutral records, remain in the
/// authority. No reader can repair membership, drop a stale row or count hidden peers.
struct DomainAgentSessionCommunicationIndex {
    typealias Endpoint = DomainAgentSessionLinkEndpointIdentity
    typealias Pair = DomainAgentSessionLinkPairKey
    typealias Grant = DomainAgentSessionLinkGrant
    typealias Page = DomainAgentSessionCommunicationPage

    private struct Entry: Equatable {
        let peer: Page.Peer
        let references: Set<DomainAgentSessionLinkReference>
    }

    private struct Freshness {
        let revision: UInt64
        let expiry: Date?
    }

    private struct Inventory {
        var revision: UInt64 = 0
        var keys: [UUID] = []
        var entries: [UUID: Entry] = [:]
        var scoped: [Pair: Freshness] = [:]
        var earliestExpiry: Date?
        var oldestRevision: UInt64?

        mutating func update(_ entry: Entry?, for id: UUID) -> Bool {
            guard entries[id] != entry else { return false }
            if (entries[id] == nil) != (entry == nil) {
                var low = 0
                var high = keys.count
                while low < high {
                    let mid = (low + high) / 2
                    if keys[mid].uuidString < id.uuidString { low = mid + 1 } else { high = mid }
                }
                if entry == nil { keys.remove(at: low) } else { keys.insert(id, at: low) }
            }
            entries[id] = entry
            return true
        }
    }

    private(set) var eligible: [UUID: Endpoint] = [:]
    private(set) var eligibilityEpochs: [UUID: UInt64] = [:]
    private(set) var ids: [Pair: Set<UUID>] = [:]
    private(set) var pairs: [UUID: Set<Pair>] = [:]
    private var scopedEndpoints: [Pair: Set<Endpoint>] = [:]
    var scopedPairs: Set<Pair> {
        Set(scopedEndpoints.keys)
    }

    private(set) var epochs: [Pair: UInt64] = [:]
    private var inventories: [Endpoint: Inventory] = [:]
    private var visible: [Pair: (Endpoint, Endpoint, DomainAgentSessionLinkRevocationFence)] = [:]

    mutating func setEligible(_ endpoint: Endpoint?, for id: UUID) {
        guard eligible[id] != endpoint else { return }
        eligibilityEpochs[id, default: 0] &+= 1
        eligible[id] = endpoint
    }

    mutating func insert(_ grant: Grant) {
        let key = grant.pair
        ids[key, default: []].insert(grant.id)
        pairs[key.lowID, default: []].insert(key)
        pairs[key.highID, default: []].insert(key)
    }

    mutating func remove(_ grant: Grant) {
        let key = grant.pair
        ids[key]?.remove(grant.id)
        guard ids[key]?.isEmpty == true else { return }
        ids[key] = nil
        for id in [key.lowID, key.highID] {
            pairs[id]?.remove(key)
            if pairs[id]?.isEmpty == true { pairs[id] = nil }
        }
    }

    /// Reconcile just the committed slots, once per mutation. The previous tuple is
    /// needed to clear a replaced incarnation even when its final record is gone.
    mutating func reconcile(
        _ key: Pair, grants: [Grant], consent: DomainDelegationScopeLinkConsent?, at date: Date,
        touched: inout Set<Endpoint>, freshnessChanges: inout Set<Endpoint>, membershipChanges: inout [(Pair, Int)]
    ) {
        let previous = visible[key]
        let scopes = Set(grants.compactMap(\.sourceScopeID))
        let stamp = consent?.publicationRevision ?? 0
        let valid = grants.filter { grant in
            guard let scopeID = grant.sourceScopeID else { return true }
            return consent?.permits(scopeID: scopeID, observer: grant.observer.sessionID, target: grant.target.sessionID, at: date) == true
        }
        let endpoints = Set(grants.flatMap { [$0.observer, $0.target] })
        // Even an expired direction needs a stamp until physical cleanup: a later
        // consent publication must not silently change the projected proof set.
        var priorEndpoints = endpoints
        if let previous { priorEndpoints.formUnion([previous.0, previous.1]) }
        if let old = scopedEndpoints[key] { priorEndpoints.formUnion(old) }
        if !scopes.isEmpty || scopedEndpoints[key] != nil {
            let freshness = Freshness(revision: stamp, expiry: consent?.earliestExpiry(scopeIDs: scopes, at: date))
            for endpoint in priorEndpoints {
                inventories[endpoint, default: Inventory()].scoped[key] = !scopes.isEmpty && endpoints.contains(endpoint) ? freshness : nil
                freshnessChanges.insert(endpoint)
            }
            scopedEndpoints[key] = scopes.isEmpty ? nil : endpoints
        }
        let low = eligible[key.lowID]
        let high = eligible[key.highID]
        let allowed = !valid.isEmpty && valid.allSatisfy {
            $0.level != nil && eligible[$0.observer.sessionID] == $0.observer && eligible[$0.target.sessionID] == $0.target
        }
        if let previous, !allowed || previous.0 != low || previous.1 != high {
            previous.2.revoke()
            visible[key] = nil
            membershipChanges.append((key, -1))
            if inventories[previous.0]?.update(nil, for: key.highID) == true { touched.insert(previous.0) }
            if inventories[previous.1]?.update(nil, for: key.lowID) == true { touched.insert(previous.1) }
        }
        guard allowed, let low, let high else { return }
        if visible[key] == nil {
            visible[key] = (low, high, .init())
            membershipChanges.append((key, 1))
        }
        let references = Set(valid.map(\.reference))
        for (caller, peer) in [(low, high), (high, low)] {
            let row = Page.Peer(
                endpoint: peer,
                yourLevel: valid.first { $0.isObservation && $0.observer == caller }?.level ?? .messages,
                peerLevel: valid.first { $0.isObservation && $0.observer == peer }?.level ?? .messages
            )
            let entry = Entry(peer: row, references: references)
            if inventories[caller, default: Inventory()].update(entry, for: peer.sessionID) { touched.insert(caller) }
        }
    }

    mutating func finish(_ changed: Set<Pair>, touched: Set<Endpoint>, freshnessChanges: Set<Endpoint>) {
        for pair in changed {
            epochs[pair, default: 0] &+= 1
        }
        for endpoint in touched {
            inventories[endpoint, default: Inventory()].revision &+= 1
        }
        for endpoint in freshnessChanges {
            let stamps = inventories[endpoint]?.scoped.values
            inventories[endpoint]?.earliestExpiry = stamps?.compactMap(\.expiry).min()
            inventories[endpoint]?.oldestRevision = stamps?.map(\.revision).min()
        }
    }

    /// A batch may replace an incarnation in either pair order. Publish only the
    /// final visible keys for each session, never the retired binding's inventory.
    func peerIDs(for id: UUID) -> [UUID] {
        eligible[id].flatMap { inventories[$0]?.keys } ?? []
    }

    func page(
        _ endpoint: Endpoint, offset: Int, limit: Int, consent: DomainDelegationScopeLinkConsent?, at date: Date,
        readiness: DomainAgentSessionCommunicationReadiness
    ) -> Page? {
        guard eligible[endpoint.sessionID] == endpoint, offset >= 0, limit >= 0 else { return nil }
        let inventory = inventories[endpoint] ?? Inventory()
        if let stamp = inventory.oldestRevision, stamp != consent?.publicationRevision { return nil }
        if let deadline = inventory.earliestExpiry, deadline <= date { return nil }
        var items: [Page.Peer] = []
        for id in inventory.keys.dropFirst(offset).prefix(limit) {
            guard let row = inventory.entries[id]?.peer, row.endpoint == eligible[id] else { return nil }
            items.append(row)
        }
        // A withdrawn peer beyond this page still invalidates the count and cursor.
        guard readiness.permitsPage(endpoint.sessionID) else { return nil }
        return Page(communicationRevision: inventory.revision, eligiblePeerCount: inventory.keys.count, items: items)
    }

    func evidence(sender: Endpoint, pair: Pair, destination: UUID) -> (Endpoint, Set<DomainAgentSessionLinkReference>, DomainAgentSessionLinkRevocationFence)? {
        guard eligible[sender.sessionID] == sender, let entry = inventories[sender]?.entries[destination],
              eligible[destination] == entry.peer.endpoint, let membership = visible[pair] else { return nil }
        return (entry.peer.endpoint, entry.references, membership.2)
    }

    func revision(for endpoint: Endpoint) -> UInt64 {
        inventories[endpoint]?.revision ?? 0
    }

    func peers(
        for endpoint: Endpoint,
        consent: DomainDelegationScopeLinkConsent?,
        at date: Date,
        readiness: DomainAgentSessionCommunicationReadiness
    ) -> (revision: UInt64, peers: [(endpoint: Endpoint, references: Set<DomainAgentSessionLinkReference>)])? {
        guard eligible[endpoint.sessionID] == endpoint else { return nil }
        let inventory = inventories[endpoint] ?? Inventory()
        if let stamp = inventory.oldestRevision, stamp != consent?.publicationRevision { return nil }
        if let deadline = inventory.earliestExpiry, deadline <= date { return nil }
        guard readiness.permitsPage(endpoint.sessionID) else { return nil }
        var result: [(endpoint: Endpoint, references: Set<DomainAgentSessionLinkReference>)] = []
        result.reserveCapacity(inventory.keys.count)
        for id in inventory.keys {
            guard let entry = inventory.entries[id], entry.peer.endpoint == eligible[id] else { return nil }
            result.append((endpoint: entry.peer.endpoint, references: entry.references))
        }
        return (revision: inventory.revision, peers: result)
    }

    var activeEndpoints: Set<Endpoint> {
        var result: Set<Endpoint> = []
        for (endpoint, inventory) in inventories where !inventory.keys.isEmpty && eligible[endpoint.sessionID] == endpoint {
            result.insert(endpoint)
        }
        return result
    }
}
