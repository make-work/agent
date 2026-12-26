import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// In-memory assertion fences, including absent slots. Unlike the persistence review these
/// remain comparable while the outbox commits this operation's own write.
struct LinkPairAssertions: Equatable {
    struct Slot: Equatable {
        let token: AgentSessionOversightIntentToken?
        let assertion: UInt64
    }

    var slots: [AgentSessionOversightIntent: Slot]
}

extension AgentSessionOversightIntentStore {
    func linkPairAssertions(_ pair: AgentSessionOversightIntent) -> LinkPairAssertions {
        let a = pair.observerSessionID, b = pair.targetSessionID
        let keys: [AgentSessionOversightIntent] = [
            .init(observerSessionID: a, targetSessionID: b),
            .init(observerSessionID: b, targetSessionID: a), pair.messagesKey
        ]
        var result = LinkPairAssertions(slots: [:])
        for key in keys {
            result.slots[key] = .init(token: token(for: key), assertion: assertionGeneration(for: key))
        }
        return result
    }
}

/// Bridge-owned reference-type store for per-endpoint monotonic communication/authority publication
/// floors and pending mixed-endpoint catalog retries. Reference semantics guarantee O(1) in-place
/// dictionary updates without Copy-on-Write copies and automatic cleanup with the bridge.
final class AgentSessionLinkCommunicationRevisionStore {
    static let maximumCrossPathRetryPassesPerEndpoint = 4

    struct Floor: Equatable {
        var communicationRevision: UInt64
        var authorityRevision: UInt64
    }

    var byEndpoint: [DomainAgentSessionLinkEndpointIdentity: Floor] = [:]
    var pendingMixedRetryEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Distinct from scheduled retry work: remains set across budget exhaustion whenever a mixed
    /// endpoint's cached peer state has not yet been published to the UI pill, so a later stable
    /// external communication refresh still repairs the pill.
    var unpublishedDirtyEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
    /// Per-endpoint remaining retry budget carried across BOTH catalog drops and coalesced
    /// communication follow-ups. Reset only on endpoint-local progress or successful publish.
    var remainingRetryPassesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Int] = [:]
}

/// Value-type endpoint set maintaining an O(1) index by session UUID so scoped refreshes never scan
/// unrelated Messages endpoints.
struct AgentSessionLinkIndexedEndpointSet {
    private(set) var all: Set<DomainAgentSessionLinkEndpointIdentity> = []
    private(set) var bySessionID: [UUID: Set<DomainAgentSessionLinkEndpointIdentity>] = [:]

    var isEmpty: Bool {
        all.isEmpty
    }

    var count: Int {
        all.count
    }

    func contains(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        all.contains(endpoint)
    }

    func endpoints(forSessionIDs sessionIDs: Set<UUID>) -> Set<DomainAgentSessionLinkEndpointIdentity> {
        guard !all.isEmpty, !sessionIDs.isEmpty else { return [] }
        var matched: Set<DomainAgentSessionLinkEndpointIdentity> = []
        for id in sessionIDs {
            if let endpoints = bySessionID[id] {
                matched.formUnion(endpoints)
            }
        }
        return matched
    }

    mutating func insert(_ endpoint: DomainAgentSessionLinkEndpointIdentity) {
        if all.insert(endpoint).inserted {
            bySessionID[endpoint.sessionID, default: []].insert(endpoint)
        }
    }

    mutating func formUnion(_ endpoints: some Sequence<DomainAgentSessionLinkEndpointIdentity>) {
        for endpoint in endpoints {
            insert(endpoint)
        }
    }

    @discardableResult
    mutating func remove(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> DomainAgentSessionLinkEndpointIdentity? {
        guard let removed = all.remove(endpoint) else { return nil }
        bySessionID[endpoint.sessionID]?.remove(endpoint)
        if bySessionID[endpoint.sessionID]?.isEmpty == true {
            bySessionID.removeValue(forKey: endpoint.sessionID)
        }
        return removed
    }

    mutating func formIntersection(_ live: Set<DomainAgentSessionLinkEndpointIdentity>) {
        guard !all.isEmpty else { return }
        let removed = all.subtracting(live)
        for endpoint in removed {
            remove(endpoint)
        }
    }

    mutating func removeAll() {
        all.removeAll()
        bySessionID.removeAll()
    }
}

/// Value-type bookkeeping store maintaining an O(1) index of automatic restoration references
/// by session UUID so every communication path shares the exact restoration gate without scans.
struct AgentSessionLinkBookkeepingStore: Sequence {
    private var storage: [DomainAgentSessionLinkReference: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping] = [:]
    private(set) var restoredBySessionID: [UUID: Set<DomainAgentSessionLinkReference>] = [:]
    private(set) var restoredByPair: [DomainAgentSessionLinkPairKey: Set<DomainAgentSessionLinkReference>] = [:]

    var isEmpty: Bool {
        storage.isEmpty
    }

    var count: Int {
        storage.count
    }

    var keys: Dictionary<DomainAgentSessionLinkReference, AgentSessionLinkRuntimeBridge.ReferenceBookkeeping>.Keys {
        storage.keys
    }

    var values: Dictionary<DomainAgentSessionLinkReference, AgentSessionLinkRuntimeBridge.ReferenceBookkeeping>.Values {
        storage.values
    }

    func makeIterator() -> Dictionary<DomainAgentSessionLinkReference, AgentSessionLinkRuntimeBridge.ReferenceBookkeeping>.Iterator {
        storage.makeIterator()
    }

    subscript(_ reference: DomainAgentSessionLinkReference) -> AgentSessionLinkRuntimeBridge.ReferenceBookkeeping? {
        get { storage[reference] }
        set {
            if let old = storage[reference], old.restoration != nil {
                unindexRestored(reference, pair: old.pair)
            }
            storage[reference] = newValue
            if let newValue, newValue.restoration != nil {
                indexRestored(reference, pair: newValue.pair)
            }
        }
    }

    @discardableResult
    mutating func removeValue(forKey reference: DomainAgentSessionLinkReference) -> AgentSessionLinkRuntimeBridge.ReferenceBookkeeping? {
        guard let old = storage.removeValue(forKey: reference) else { return nil }
        if old.restoration != nil {
            unindexRestored(reference, pair: old.pair)
        }
        return old
    }

    mutating func removeAll() {
        storage.removeAll()
        restoredBySessionID.removeAll()
        restoredByPair.removeAll()
    }

    private mutating func indexRestored(_ reference: DomainAgentSessionLinkReference, pair: AgentSessionOversightIntent) {
        restoredBySessionID[pair.observerSessionID, default: []].insert(reference)
        restoredBySessionID[pair.targetSessionID, default: []].insert(reference)
        if let key = DomainAgentSessionLinkPairKey(pair.observerSessionID, pair.targetSessionID) {
            restoredByPair[key, default: []].insert(reference)
        }
    }

    private mutating func unindexRestored(_ reference: DomainAgentSessionLinkReference, pair: AgentSessionOversightIntent) {
        for id in [pair.observerSessionID, pair.targetSessionID] {
            restoredBySessionID[id]?.remove(reference)
            if restoredBySessionID[id]?.isEmpty == true {
                restoredBySessionID.removeValue(forKey: id)
            }
        }
        if let key = DomainAgentSessionLinkPairKey(pair.observerSessionID, pair.targetSessionID) {
            restoredByPair[key]?.remove(reference)
            if restoredByPair[key]?.isEmpty == true {
                restoredByPair.removeValue(forKey: key)
            }
        }
    }
}

/// Cohesive owner for bidirectional peer discovery (`list view=peers`), peer messaging
/// (`op=message`), communication-lane prompt/reducer projection, and synchronous handoff proofs.
@AgentSessionActor
enum AgentSessionLinkPeerCommunication {
    struct SurfaceStamp: Equatable {
        let revision: UInt64
        let isAvailable: Bool
        let hasActivePeers: Bool
        let blockedCount: Int
    }

    enum PeerListResult: Equatable {
        case success(
            communicationRevision: UInt64,
            eligiblePeerCount: Int,
            items: [AgentSessionLinkPromptConnectionItem]
        )
        case unavailable
        case shuttingDown
    }

    enum PeerMessageDisposition: Equatable {
        case accepted
        case messagePending
        case rateLimited
        case messageQueueFull
        case unavailable
        case shuttingDown
    }

    /// One-shot host restoration census reused across all restored references in a single lookup or
    /// refresh pass so checking N restored grants performs at most one window-discovery census.
    @AgentSessionActor
    struct RestorationCensus {
        let isFrozen: Bool
        let coverage: AgentSessionDormantCoverage?
        let topologyAdmitsRestore: Bool
        let discoveryComplete: Bool

        static func capture(bridge: AgentSessionLinkRuntimeBridge) -> Self {
            let coverage = bridge.host?.agentSessionLinkDormantCoverage()
            let topologyAdmits = bridge.host?.agentSessionLinkRestoreTopologyState().admitsAutomaticRestore ?? false
            let discovery = bridge.host?.agentSessionLinkDiscoveryStates() ?? []
            return Self(
                isFrozen: bridge.isFrozenForTermination,
                coverage: coverage,
                topologyAdmitsRestore: topologyAdmits,
                discoveryComplete: !discovery.isEmpty && discovery.allSatisfy(\.isComplete)
            )
        }

        func allows(_ record: AgentSessionLinkRuntimeBridge.ReferenceBookkeeping) -> Bool {
            guard let restoration = record.restoration else { return true }
            guard !isFrozen,
                  AgentSessionLinkRuntimeBridge.deletionRefusal(for: record.pair) == nil,
                  let coverage,
                  topologyAdmitsRestore,
                  discoveryComplete,
                  coverage.counts[record.pair.observerSessionID, default: 0] == 0,
                  coverage.counts[record.pair.targetSessionID, default: 0] == 0
            else { return false }
            if case let .establishing(generation) = restoration, generation != coverage.generation {
                return false
            }
            return true
        }
    }

    /// O(1) fast path when a session owns no automatic restored grants; otherwise checks the shared
    /// restoration gate only against this session's indexed restored references using one census.
    static func blockedRestoredReferences(
        for sessionID: UUID,
        bridge: AgentSessionLinkRuntimeBridge,
        census: RestorationCensus? = nil
    ) -> Set<DomainAgentSessionLinkReference> {
        guard let restored = bridge.bookkeepingByReference.restoredBySessionID[sessionID], !restored.isEmpty else {
            return []
        }
        let activeCensus = census ?? .capture(bridge: bridge)
        var blocked: Set<DomainAgentSessionLinkReference> = []
        for reference in restored {
            #if DEBUG
                test_restoredBlockedCheckVisits += 1
            #endif
            if let record = bridge.bookkeepingByReference[reference], !activeCensus.allows(record) {
                blocked.insert(reference)
            }
        }
        return blocked
    }

    /// O(1) pair-scoped blocked restored-reference lookup for single-pair sends (checks at most
    /// the <= 2 restored grants belonging to this exact pair rather than all hub restored grants).
    static func blockedRestoredReferences(
        forPair firstSessionID: UUID,
        _ secondSessionID: UUID,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> Set<DomainAgentSessionLinkReference> {
        guard let key = DomainAgentSessionLinkPairKey(firstSessionID, secondSessionID),
              let restored = bridge.bookkeepingByReference.restoredByPair[key],
              !restored.isEmpty
        else {
            return []
        }
        let activeCensus = RestorationCensus.capture(bridge: bridge)
        var blocked: Set<DomainAgentSessionLinkReference> = []
        for reference in restored {
            #if DEBUG
                test_restoredBlockedCheckVisits += 1
            #endif
            if let record = bridge.bookkeepingByReference[reference], !activeCensus.allows(record) {
                blocked.insert(reference)
            }
        }
        return blocked
    }

    static func blockedRestoredReferences(
        for sessionIDs: Set<UUID>,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> [UUID: Set<DomainAgentSessionLinkReference>] {
        var result: [UUID: Set<DomainAgentSessionLinkReference>] = [:]
        var sharedCensus: RestorationCensus?
        for sessionID in sessionIDs {
            guard let restored = bridge.bookkeepingByReference.restoredBySessionID[sessionID], !restored.isEmpty else {
                continue
            }
            let census = sharedCensus ?? {
                let captured = RestorationCensus.capture(bridge: bridge)
                sharedCensus = captured
                return captured
            }()
            let blocked = blockedRestoredReferences(for: sessionID, bridge: bridge, census: census)
            if !blocked.isEmpty {
                result[sessionID] = blocked
            }
        }
        return result
    }

    /// Synchronous handoff/replay restoration check for an active membership inventory.
    /// Compares the exact current blocked restored-reference set against the set already excluded
    /// when this inventory was built so one blocked restored link never blocks unrelated valid peers.
    static func restorationAllowsMembership(
        bridge: AgentSessionLinkRuntimeBridge,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        membership: AgentSessionLinkOutboundPromptClaim.MembershipComponent
    ) -> Bool {
        guard membership.kind == .inventory else { return true }
        let blocked = blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge)
        guard blocked == membership.excludedRestoredReferences else { return false }
        for reference in membership.renderedOutboundReferences where blocked.contains(reference) {
            return false
        }
        return true
    }

    /// Resolves ONLY the requested page's peers against exact live candidates (`includeLocation: false`).
    /// Never repairs the index, never falls back to workspace/path names, and fails closed if any
    /// peer binding is stale or ambiguous.
    static func buildConnectionItems(
        from page: DomainAgentSessionCommunicationPage,
        host: AgentSessionLinkEndpointHost?,
        freshCandidatesBySessionID: [UUID: [AgentSessionLinkEndpointCandidate]]? = nil
    ) -> [AgentSessionLinkPromptConnectionItem]? {
        guard !page.items.isEmpty else { return [] }
        guard let host else { return nil }
        var bySessionID: [UUID: [AgentSessionLinkEndpointCandidate]]
        if let freshCandidatesBySessionID {
            bySessionID = freshCandidatesBySessionID
            let missingIDs = Set(page.items.map(\.endpoint.sessionID)).subtracting(bySessionID.keys)
            if !missingIDs.isEmpty {
                let fetched = host.agentSessionLinkCandidates(forSessionIDs: missingIDs, includeLocation: false)
                for (id, matches) in fetched {
                    bySessionID[id] = matches
                }
            }
        } else {
            let ids = Set(page.items.map(\.endpoint.sessionID))
            bySessionID = host.agentSessionLinkCandidates(forSessionIDs: ids, includeLocation: false)
        }
        var rows: [AgentSessionLinkPromptConnectionItem] = []
        rows.reserveCapacity(page.items.count)
        for peer in page.items {
            guard let matches = bySessionID[peer.endpoint.sessionID],
                  matches.count == 1,
                  matches[0].domainEndpoint == peer.endpoint
            else {
                return nil
            }
            rows.append(AgentSessionLinkPromptConnectionItem(
                sessionID: peer.endpoint.sessionID,
                name: matches[0].displayName,
                yourLevel: peer.yourLevel,
                peerLevel: peer.peerLevel
            ))
        }
        return rows
    }

    /// Combines outbound oversight inventory and bounded bidirectional communication rows from one
    /// authority snapshot. Filters restoration-blocked outbound grants before flags, counts,
    /// rendering, and proof checks so a blocked restored outbound link never breaks unrelated peers.
    static func promptInventory(
        outbound: DomainAgentSessionLinkInventory,
        communication: DomainAgentSessionLinkAuthority.CommunicationEndpointSnapshot?,
        host: AgentSessionLinkEndpointHost?,
        freshCandidatesBySessionID: [UUID: [AgentSessionLinkEndpointCandidate]],
        freshCandidates: [AgentSessionLinkEndpointCandidate],
        excludedRestoredReferences: Set<DomainAgentSessionLinkReference> = []
    ) -> AgentSessionLinkPromptInventory {
        let filteredOutbound: DomainAgentSessionLinkInventory = if excludedRestoredReferences.isEmpty {
            outbound
        } else {
            DomainAgentSessionLinkInventory(
                sessionID: outbound.sessionID,
                linkSetRevision: outbound.linkSetRevision,
                authorityRevision: outbound.authorityRevision,
                items: outbound.items.filter { item in
                    !excludedRestoredReferences.contains(
                        DomainAgentSessionLinkReference(linkID: item.linkID, generation: item.generation)
                    )
                }
            )
        }
        let bySessionID = Dictionary(grouping: freshCandidates, by: \.sessionID)
        let createdByYou: (UUID) -> Bool = { [weak host] targetID in
            guard let matches = bySessionID[targetID], matches.count == 1 else { return false }
            return host?.agentSessionLinkLaneProvenance(for: matches[0].domainEndpoint)
                == filteredOutbound.sessionID
        }
        let commRevision = communication?.revision ?? 0
        let isCommSuspended = communication?.isCommunicationSuspended ?? false
        let outboundSuspendedByRestoration = filteredOutbound.items.isEmpty && !outbound.items.isEmpty
        if let comm = communication,
           let page = comm.page,
           page.eligiblePeerCount > 0,
           let connections = buildConnectionItems(
               from: page,
               host: host,
               freshCandidatesBySessionID: freshCandidatesBySessionID
           )
        {
            let commPeers = comm.peers.map {
                AgentSessionLinkPassiveStatusNotices.CommunicationPeer(
                    endpoint: $0.endpoint,
                    references: $0.references,
                    membershipGeneration: $0.membershipGeneration
                )
            }
            return AgentSessionLinkPromptInventory(
                filteredOutbound,
                createdByYou: createdByYou,
                communicationRevision: commRevision,
                eligiblePeerCount: page.eligiblePeerCount,
                connections: connections,
                communicationPeers: commPeers,
                isCommunicationSuspended: false,
                excludedRestoredReferences: excludedRestoredReferences
            )
        }
        return AgentSessionLinkPromptInventory(
            filteredOutbound,
            createdByYou: createdByYou,
            communicationRevision: commRevision,
            eligiblePeerCount: 0,
            connections: [],
            communicationPeers: [],
            isCommunicationSuspended: isCommSuspended || outboundSuspendedByRestoration,
            excludedRestoredReferences: excludedRestoredReferences
        )
    }

    static func buildPromptInventory(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkPromptInventory? {
        guard !bridge.isFrozenForTermination, let host = bridge.host else { return nil }
        let blocked = blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge)
        let tracked = bridge.passiveNoticesByObserver[endpoint]?.trackedCommunicationPeerEndpoints(
            nowMonotonic: bridge.monotonicNow()
        ) ?? []
        let inputs = await bridge.authority.promptInventoryInputs(
            for: endpoint,
            communicationPageLimit: AgentSessionLinkPrompts.maximumPromptConnectionRows,
            trackedPeerEndpoints: tracked,
            excludingReferences: blocked
        )
        guard !bridge.isFrozenForTermination, bridge.host === host else { return nil }
        var ids = Set(inputs.outbound.items.map(\.targetSessionID))
        if let page = inputs.communication.page {
            ids.formUnion(page.items.map(\.endpoint.sessionID))
        }
        let candidatesByID = ids.isEmpty ? [:] : host.agentSessionLinkCandidates(forSessionIDs: ids, includeLocation: false)
        let flatCandidates = candidatesByID.values.flatMap(\.self)
        return promptInventory(
            outbound: inputs.outbound,
            communication: inputs.communication,
            host: host,
            freshCandidatesBySessionID: candidatesByID,
            freshCandidates: flatCandidates,
            excludedRestoredReferences: blocked
        )
    }

    #if DEBUG
        /// Test hook invoked inside `resolveCommunicationAfterProjectionAwait` right after the
        /// requery snapshot returns so tests can deterministically inject concurrent edits or
        /// peer enqueues inside the requery branch.
        static var test_duringProjectionCommunicationRequery: (@AgentSessionActor () async -> Void)?
        /// Test hook invoked inside `sendPeerMessage` right after `authority.communicationProof`
        /// returns so tests can hold a live proof issued at revision `r` across concurrent edits.
        static var test_afterSendPeerMessageProof: (@AgentSessionActor (DomainAgentSessionCommunicationProof) async -> Void)?
        /// Test hook invoked inside `activateRestoredMessages` after prompt holds are acquired
        /// and right before `authority.commitPairEdit(edit)` runs.
        static var test_beforeRestoredMessagesCommit: (@AgentSessionActor () async -> Void)?
        /// Test hook invoked inside `ensureScopedLinkConsent` right before installing capability
        /// elevation so concurrent authorization coalescing can be tested deterministically.
        static var test_beforeScopedConsentElevationInstall: (@AgentSessionActor () async -> Void)?
        /// Test hook invoked synchronously when a concurrent caller joins an in-flight
        /// `ensureScopedLinkConsent` setup task.
        static var test_onScopedConsentInstallJoin: (@AgentSessionActor () -> Void)?
        /// Counts individual restored-reference gate checks across sends/projections for O(1) tests.
        static var test_restoredBlockedCheckVisits = 0
    #endif

    #if DEBUG
        static func test_scheduleCoalescedCommunicationRefresh(
            bridge: AgentSessionLinkRuntimeBridge,
            for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>,
            invalidateCatalog: Bool = true
        ) {
            scheduleCoalescedCommunicationRefresh(bridge: bridge, for: endpoints, invalidateCatalog: invalidateCatalog)
        }

        static func test_waitForCoalescedCommunicationRefresh(bridge: AgentSessionLinkRuntimeBridge) async {
            while let task = coalescedRefreshByBridge[ObjectIdentifier(bridge)]?.task {
                await task.value
            }
        }

        static func test_hasCoalescedRefreshState(for bridge: AgentSessionLinkRuntimeBridge) -> Bool {
            coalescedRefreshByBridge[ObjectIdentifier(bridge)] != nil
        }

        /// Joins only already-pending projection and coalesced communication refresh tasks without
        /// starting any extra full catalog pass.
        static func test_drainPendingProjections(bridge: AgentSessionLinkRuntimeBridge) async {
            while true {
                let refreshTask = bridge.refreshTask
                let coalescedTask = coalescedRefreshByBridge[ObjectIdentifier(bridge)]?.task
                guard refreshTask != nil || coalescedTask != nil else { return }
                if let refreshTask {
                    await refreshTask.value
                }
                if let coalescedTask {
                    await coalescedTask.value
                }
            }
        }
    #endif

    private struct PostAwaitCommunicationCheck {
        let blockedNow: Set<DomainAgentSessionLinkReference>
        let trackedNow: Set<DomainAgentSessionLinkEndpointIdentity>
        let isStale: Bool
    }

    private final class CoalescedRefreshState {
        static let maximumWorkerPassesPerEndpoint = 2

        /// Maps each queued endpoint to whether catalog invalidation is requested.
        var pendingInvalidateByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Bool] = [:]
        /// Per-endpoint remaining worker passes (never a global cap across unrelated endpoints).
        var remainingPassesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: Int] = [:]
        var task: Task<Void, Never>?
    }

    private static var coalescedRefreshByBridge: [ObjectIdentifier: CoalescedRefreshState] = [:]
    private static var scopedConsentInstallTaskByBridge: [ObjectIdentifier: Task<Bool, Never>] = [:]

    static func recordPublishedCommunicationRevision(
        communicationRevision: UInt64,
        authorityRevision: UInt64,
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) {
        guard !bridge.isFrozenForTermination else { return }
        let store = bridge.communicationRevisionStore
        if let existing = store.byEndpoint[endpoint] {
            // Keep global authorityRevision in the staleness floor, but reset this endpoint's
            // retry budget ONLY on endpoint-local communicationRevision progress so unrelated
            // global authority traffic cannot keep renewing a drifting endpoint's budget.
            let localProgress = communicationRevision > existing.communicationRevision
            store.byEndpoint[endpoint] = AgentSessionLinkCommunicationRevisionStore.Floor(
                communicationRevision: max(existing.communicationRevision, communicationRevision),
                authorityRevision: max(existing.authorityRevision, authorityRevision)
            )
            if localProgress {
                store.remainingRetryPassesByEndpoint.removeValue(forKey: endpoint)
            }
        } else {
            store.byEndpoint[endpoint] = AgentSessionLinkCommunicationRevisionStore.Floor(
                communicationRevision: communicationRevision,
                authorityRevision: authorityRevision
            )
            store.remainingRetryPassesByEndpoint.removeValue(forKey: endpoint)
        }
        bridge.syncSidebarOversightMetadataToPresentation()
    }

    private static func consumeCrossPathRetryBudget(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> Bool {
        let store = bridge.communicationRevisionStore
        let remaining = store.remainingRetryPassesByEndpoint[endpoint]
            ?? AgentSessionLinkCommunicationRevisionStore.maximumCrossPathRetryPassesPerEndpoint
        guard remaining > 0 else {
            store.remainingRetryPassesByEndpoint[endpoint] = 0
            store.pendingMixedRetryEndpoints.remove(endpoint)
            bridge.lastPublishedCommunicationSurfaceByEndpoint.removeValue(forKey: endpoint)
            return false
        }
        store.remainingRetryPassesByEndpoint[endpoint] = remaining - 1
        return true
    }

    private static func resetCrossPathRetryBudget(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) {
        bridge.communicationRevisionStore.remainingRetryPassesByEndpoint.removeValue(forKey: endpoint)
    }

    static func isProjectionStale(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        authorityRevision: UInt64,
        communicationRevision: UInt64?,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> Bool {
        guard let floor = bridge.communicationRevisionStore.byEndpoint[endpoint] else { return false }
        if authorityRevision < floor.authorityRevision { return true }
        if let communicationRevision, communicationRevision < floor.communicationRevision { return true }
        return false
    }

    static func didDropCatalogProjection(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) {
        guard !bridge.isFrozenForTermination else { return }
        bridge.communicationRevisionStore.unpublishedDirtyEndpoints.insert(endpoint)
        guard consumeCrossPathRetryBudget(for: endpoint, bridge: bridge) else { return }
        bridge.communicationRevisionStore.pendingMixedRetryEndpoints.insert(endpoint)
        _ = bridge.enqueueProjectionRefresh(.sessions([endpoint.sessionID]))
    }

    static func resolvedMenuInputs(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        catalog: DomainAgentSessionLinkPresentationSnapshot,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> DomainAgentSessionLinkEndpointProjectionInputs {
        if let existing = catalog.inputs[endpoint] {
            let communicationRevision = catalog.communicationSnapshots[endpoint]?.revision
                ?? existing.communication?.communicationRevision
            if isProjectionStale(
                for: endpoint,
                authorityRevision: existing.outbound.authorityRevision,
                communicationRevision: communicationRevision,
                bridge: bridge
            ) {
                return DomainAgentSessionLinkEndpointProjectionInputs(
                    outbound: existing.outbound,
                    inbound: existing.inbound,
                    outboundTargetEndpoints: existing.outboundTargetEndpoints,
                    inboundObserverEndpoints: existing.inboundObserverEndpoints,
                    activeOutboundObserverEndpoints: existing.activeOutboundObserverEndpoints,
                    notices: existing.notices,
                    communication: existing.communication,
                    messagesPeers: bridge.cachedMessagesPeersByEndpoint[endpoint] ?? []
                )
            }
            return existing
        }
        return DomainAgentSessionLinkEndpointProjectionInputs(
            outbound: DomainAgentSessionLinkInventory(
                sessionID: endpoint.sessionID,
                linkSetRevision: 0,
                authorityRevision: catalog.authorityRevision,
                items: []
            ),
            inbound: DomainAgentSessionLinkInventory(
                sessionID: endpoint.sessionID,
                linkSetRevision: 0,
                authorityRevision: catalog.authorityRevision,
                items: []
            ),
            outboundTargetEndpoints: [:],
            inboundObserverEndpoints: [:],
            activeOutboundObserverEndpoints: catalog.activeOutboundObserverEndpoints,
            notices: [],
            messagesPeers: bridge.cachedMessagesPeersByEndpoint[endpoint] ?? []
        )
    }

    private static func publishedCommunicationRevision(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        bridge: AgentSessionLinkRuntimeBridge
    ) -> AgentSessionLinkCommunicationRevisionStore.Floor? {
        bridge.communicationRevisionStore.byEndpoint[endpoint]
    }

    /// Coalesces first-time scoped-consent + capability-elevation installation per bridge so a
    /// concurrent caller never observes `scopedLinkConsentInstalled == true` before elevation,
    /// consent installation, and the initial communication-consent refresh have all completed.
    static func ensureScopedLinkConsent(bridge: AgentSessionLinkRuntimeBridge) async -> Bool {
        if bridge.scopedLinkConsentInstalled {
            return await bridge.authority.installScopeConsent(bridge.delegationScopes.linkConsent)
        }
        let key = ObjectIdentifier(bridge)
        if let inFlight = scopedConsentInstallTaskByBridge[key] {
            #if DEBUG
                test_onScopedConsentInstallJoin?()
            #endif
            return await inFlight.value
        }
        let task = Task<Bool, Never> { @AgentSessionActor [weak bridge] in
            defer { scopedConsentInstallTaskByBridge.removeValue(forKey: key) }
            guard let bridge, !bridge.isFrozenForTermination else { return false }
            bridge.delegationScopes.liveScopesDidChange = { [weak bridge] in
                Task { @AgentSessionActor [weak bridge] in
                    guard let bridge, !bridge.isFrozenForTermination else { return }
                    // Includes the existing expiry timer; peer reads never repair stale consent.
                    _ = await bridge.authority.refreshCommunicationConsent()
                    bridge.noteTopologyMayHaveChanged()
                }
            }
            bridge.delegationScopes.scopesDidInvalidate = { [weak bridge] ids in
                Task { @AgentSessionActor [weak bridge] in
                    guard let bridge, !bridge.isFrozenForTermination else { return }
                    let captured = bridge.bookkeepingByReference
                    let notices = await bridge.authority.revokeLinks(sourceScopeIDs: ids)
                    await bridge.reconcile(after: notices, capturedBookkeeping: captured)
                }
            }
            #if DEBUG
                await test_beforeScopedConsentElevationInstall?()
            #endif
            guard !bridge.isFrozenForTermination else { return false }
            await bridge.authority.installCapabilityElevation(
                bridge.delegationScopes.authorization.linkCapabilityElevation
            )
            guard !bridge.isFrozenForTermination,
                  await bridge.authority.installScopeConsent(bridge.delegationScopes.linkConsent)
            else {
                return false
            }
            _ = await bridge.authority.refreshCommunicationConsent()
            guard !bridge.isFrozenForTermination else { return false }
            bridge.scopedLinkConsentInstalled = true
            return true
        }
        scopedConsentInstallTaskByBridge[key] = task
        return await task.value
    }

    /// Single authoritative post-await staleness predicate shared by both
    /// `resolveCommunicationAfterProjectionAwait` and `refreshCommunicationProjection`.
    /// Flags staleness whenever:
    /// 1. The restoration exclusion set drifted,
    /// 2. The live reducer's communication revision advanced past the snapshot, OR
    /// 3. Unqueried tracked senders exist while the snapshot would advance the reducer's revision
    ///    or carries a stale zero-peer page.
    private static func evaluatePostAwaitCommunication(
        bridge: AgentSessionLinkRuntimeBridge,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        snapshot: DomainAgentSessionLinkAuthority.CommunicationEndpointSnapshot?,
        queriedPeers: Set<DomainAgentSessionLinkEndpointIdentity>,
        blockedBefore: Set<DomainAgentSessionLinkReference>,
        authorityRevision: UInt64? = nil
    ) -> PostAwaitCommunicationCheck {
        let blockedNow = blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge)
        let liveReducer = bridge.passiveNoticesByObserver[endpoint]
        let trackedNow = liveReducer?.trackedCommunicationPeerEndpoints(nowMonotonic: bridge.monotonicNow()) ?? []
        let blockedDrifted = blockedNow != blockedBefore
        let revisionBehindReducer = if let liveReducer, let snapshot {
            snapshot.revision < liveReducer.communicationRevision
        } else {
            false
        }
        let revisionBehindPublished = if let floor = publishedCommunicationRevision(for: endpoint, bridge: bridge) {
            (snapshot.map { $0.revision < floor.communicationRevision } ?? false)
                || (authorityRevision.map { $0 < floor.authorityRevision } ?? false)
        } else {
            false
        }
        let unqueriedTrackedNeedsRequery = if let liveReducer, let snapshot {
            !trackedNow.subtracting(queriedPeers).isEmpty
                && (
                    snapshot.revision > liveReducer.communicationRevision
                        || (snapshot.page?.eligiblePeerCount ?? 0) == 0
                )
        } else {
            false
        }
        return PostAwaitCommunicationCheck(
            blockedNow: blockedNow,
            trackedNow: trackedNow,
            isStale: blockedDrifted || revisionBehindReducer || revisionBehindPublished || unqueriedTrackedNeedsRequery
        )
    }

    /// Schedules a coalesced communication follow-up refresh with per-endpoint bounded retry budgets.
    /// Fresh external arrivals always receive a full per-endpoint budget and are drained until no
    /// runnable work remains (never stranded by earlier batches or another endpoint's drift).
    /// Continuous drift on one endpoint stops once its own budget is exhausted and clears its
    /// cached surface stamp so the next communication/projection event repairs cleanly.
    private static func scheduleCoalescedCommunicationRefresh(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>,
        invalidateCatalog: Bool,
        isRetryContinuation: Bool = false
    ) {
        guard !endpoints.isEmpty else { return }
        let key = ObjectIdentifier(bridge)
        guard !bridge.isFrozenForTermination, bridge.host != nil else {
            if let existing = coalescedRefreshByBridge.removeValue(forKey: key) {
                existing.pendingInvalidateByEndpoint.removeAll()
                existing.remainingPassesByEndpoint.removeAll()
            }
            return
        }
        let state = coalescedRefreshByBridge[key] ?? {
            let created = CoalescedRefreshState()
            coalescedRefreshByBridge[key] = created
            return created
        }()
        for endpoint in endpoints {
            state.pendingInvalidateByEndpoint[endpoint] =
                (state.pendingInvalidateByEndpoint[endpoint] ?? false) || invalidateCatalog
            if !isRetryContinuation {
                state.remainingPassesByEndpoint[endpoint] = CoalescedRefreshState.maximumWorkerPassesPerEndpoint
                resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
            } else if state.remainingPassesByEndpoint[endpoint] == nil {
                state.remainingPassesByEndpoint[endpoint] = CoalescedRefreshState.maximumWorkerPassesPerEndpoint
            }
        }
        guard state.task == nil else { return }
        state.task = Task { @AgentSessionActor [weak bridge] in
            defer {
                state.task = nil
                if state.pendingInvalidateByEndpoint.isEmpty
                    || bridge == nil
                    || bridge?.isFrozenForTermination == true
                    || bridge?.host == nil
                {
                    state.pendingInvalidateByEndpoint.removeAll()
                    state.remainingPassesByEndpoint.removeAll()
                    coalescedRefreshByBridge.removeValue(forKey: key)
                } else if let bridge {
                    // Defensive handoff if fresh work arrived on the final turn before exit.
                    let remaining = state.pendingInvalidateByEndpoint
                    state.pendingInvalidateByEndpoint.removeAll()
                    let invalidate = Set(remaining.filter(\.value).keys)
                    let nonInvalidate = Set(remaining.filter { !$0.value }.keys)
                    if !invalidate.isEmpty {
                        scheduleCoalescedCommunicationRefresh(
                            bridge: bridge, for: invalidate, invalidateCatalog: true, isRetryContinuation: true
                        )
                    }
                    if !nonInvalidate.isEmpty {
                        scheduleCoalescedCommunicationRefresh(
                            bridge: bridge, for: nonInvalidate, invalidateCatalog: false, isRetryContinuation: true
                        )
                    }
                }
            }
            while !state.pendingInvalidateByEndpoint.isEmpty {
                guard let bridge, !bridge.isFrozenForTermination, bridge.host != nil else {
                    state.pendingInvalidateByEndpoint.removeAll()
                    state.remainingPassesByEndpoint.removeAll()
                    return
                }
                let batch = state.pendingInvalidateByEndpoint
                state.pendingInvalidateByEndpoint.removeAll()
                let invalidateEndpoints = Set(batch.filter(\.value).keys)
                let nonInvalidateEndpoints = Set(batch.filter { !$0.value }.keys)

                var unresolved: [(DomainAgentSessionLinkEndpointIdentity, Bool)] = []
                if !invalidateEndpoints.isEmpty {
                    let stillDrifting = await refreshCommunicationProjectionReturningUnresolved(
                        bridge: bridge,
                        for: invalidateEndpoints,
                        invalidateCatalog: true
                    )
                    unresolved.append(contentsOf: stillDrifting.map { ($0, true) })
                }
                if !nonInvalidateEndpoints.isEmpty {
                    let stillDrifting = await refreshCommunicationProjectionReturningUnresolved(
                        bridge: bridge,
                        for: nonInvalidateEndpoints,
                        invalidateCatalog: false
                    )
                    unresolved.append(contentsOf: stillDrifting.map { ($0, false) })
                }

                guard !bridge.isFrozenForTermination, bridge.host != nil else {
                    state.pendingInvalidateByEndpoint.removeAll()
                    state.remainingPassesByEndpoint.removeAll()
                    return
                }
                let unresolvedSet = Set(unresolved.map(\.0))
                for endpoint in batch.keys where !unresolvedSet.contains(endpoint) && state.pendingInvalidateByEndpoint[endpoint] == nil {
                    state.remainingPassesByEndpoint.removeValue(forKey: endpoint)
                }
                for (endpoint, shouldInvalidate) in unresolved {
                    if state.pendingInvalidateByEndpoint[endpoint] != nil {
                        state.pendingInvalidateByEndpoint[endpoint] =
                            (state.pendingInvalidateByEndpoint[endpoint] ?? false) || shouldInvalidate
                        continue
                    }
                    let remaining = (state.remainingPassesByEndpoint[endpoint] ?? 0) - 1
                    if remaining > 0, consumeCrossPathRetryBudget(for: endpoint, bridge: bridge) {
                        state.remainingPassesByEndpoint[endpoint] = remaining
                        state.pendingInvalidateByEndpoint[endpoint] = shouldInvalidate
                    } else {
                        // Exhausted this endpoint's self-retry budget under continuous drift: stop
                        // spinning and clear cached surface stamp so the next lifecycle,
                        // communication, or projection event always re-invalidates cleanly.
                        state.remainingPassesByEndpoint.removeValue(forKey: endpoint)
                        bridge.communicationRevisionStore.pendingMixedRetryEndpoints.remove(endpoint)
                        bridge.lastPublishedCommunicationSurfaceByEndpoint.removeValue(forKey: endpoint)
                    }
                }
            }
        }
    }

    /// Re-acquires ONE coherent communication snapshot (`page` + `peers` + `revision`) if the
    /// shared post-await staleness predicate flags drift. NEVER relabels an older page with a
    /// newer revision; returns `nil` and schedules a bounded coalesced follow-up refresh if a
    /// second drift occurs during re-query.
    static func resolveCommunicationAfterProjectionAwait(
        bridge: AgentSessionLinkRuntimeBridge,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        snapshot: DomainAgentSessionLinkAuthority.CommunicationEndpointSnapshot?,
        queriedBefore: Set<DomainAgentSessionLinkEndpointIdentity>,
        blockedBefore: Set<DomainAgentSessionLinkReference>,
        authorityRevision: UInt64
    ) async -> (
        snapshot: DomainAgentSessionLinkAuthority.CommunicationEndpointSnapshot?,
        queriedPeers: Set<DomainAgentSessionLinkEndpointIdentity>,
        blocked: Set<DomainAgentSessionLinkReference>
    )? {
        // If a newer direct publication already committed at a strictly higher communication or
        // authority revision, drop this whole catalog projection so stale `monitor.props` cannot
        // overwrite fresher peer rows, and schedule a fresh coalesced catalog pass instead.
        if isProjectionStale(
            for: endpoint,
            authorityRevision: authorityRevision,
            communicationRevision: snapshot?.revision,
            bridge: bridge
        ) {
            didDropCatalogProjection(for: endpoint, bridge: bridge)
            return nil
        }
        let initial = evaluatePostAwaitCommunication(
            bridge: bridge,
            endpoint: endpoint,
            snapshot: snapshot,
            queriedPeers: queriedBefore,
            blockedBefore: blockedBefore,
            authorityRevision: authorityRevision
        )
        guard initial.isStale else {
            bridge.communicationRevisionStore.pendingMixedRetryEndpoints.remove(endpoint)
            bridge.communicationRevisionStore.unpublishedDirtyEndpoints.remove(endpoint)
            resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
            if let snapshot {
                recordPublishedCommunicationRevision(
                    communicationRevision: snapshot.revision,
                    authorityRevision: authorityRevision,
                    for: endpoint,
                    bridge: bridge
                )
            }
            return (snapshot, queriedBefore, blockedBefore)
        }
        let refreshed = await bridge.authority.communicationSnapshot(
            for: endpoint,
            limit: AgentSessionLinkPrompts.maximumPromptConnectionRows,
            trackedPeerEndpoints: initial.trackedNow,
            excludingReferences: initial.blockedNow
        )
        #if DEBUG
            if let hook = test_duringProjectionCommunicationRequery {
                await hook()
            }
        #endif
        guard !bridge.isFrozenForTermination else { return nil }
        if isProjectionStale(
            for: endpoint,
            authorityRevision: authorityRevision,
            communicationRevision: refreshed.revision,
            bridge: bridge
        ) {
            didDropCatalogProjection(for: endpoint, bridge: bridge)
            return nil
        }
        let postRequery = evaluatePostAwaitCommunication(
            bridge: bridge,
            endpoint: endpoint,
            snapshot: refreshed,
            queriedPeers: initial.trackedNow,
            blockedBefore: initial.blockedNow,
            authorityRevision: authorityRevision
        )
        guard !postRequery.isStale else {
            bridge.communicationRevisionStore.unpublishedDirtyEndpoints.insert(endpoint)
            guard consumeCrossPathRetryBudget(for: endpoint, bridge: bridge) else { return nil }
            bridge.communicationRevisionStore.pendingMixedRetryEndpoints.insert(endpoint)
            scheduleCoalescedCommunicationRefresh(
                bridge: bridge,
                for: [endpoint],
                invalidateCatalog: true,
                isRetryContinuation: true
            )
            return nil
        }
        bridge.communicationRevisionStore.pendingMixedRetryEndpoints.remove(endpoint)
        bridge.communicationRevisionStore.unpublishedDirtyEndpoints.remove(endpoint)
        resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
        recordPublishedCommunicationRevision(
            communicationRevision: refreshed.revision,
            authorityRevision: authorityRevision,
            for: endpoint,
            bridge: bridge
        )
        return (refreshed, initial.trackedNow, initial.blockedNow)
    }

    /// Refreshes tool advertisement, prompt connection inventories, and any existing passive
    /// reducer for endpoints whose communication membership or eligibility changed — strictly
    /// O(endpoints.count), never entering the observation `presentationSnapshot` or menu lane.
    /// Evaluates the shared post-await staleness predicate AFTER ALL awaits before publishing or
    /// reconciling, reacquiring coherent snapshots within a bounded retry loop and scheduling a
    /// per-endpoint bounded coalesced follow-up if drift persists.
    static func refreshCommunicationProjection(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>,
        invalidateCatalog: Bool = true
    ) async {
        for endpoint in endpoints {
            resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
        }
        let unresolved = await refreshCommunicationProjectionReturningUnresolved(
            bridge: bridge,
            for: endpoints,
            invalidateCatalog: invalidateCatalog,
            isExternalRefresh: true
        )
        if !unresolved.isEmpty {
            // Fresh external refresh must receive a fresh worker pass budget rather than inheriting
            // depleted passes from an earlier retry run.
            scheduleCoalescedCommunicationRefresh(
                bridge: bridge,
                for: unresolved,
                invalidateCatalog: invalidateCatalog,
                isRetryContinuation: false
            )
        }
    }

    private static func refreshCommunicationProjectionReturningUnresolved(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>,
        invalidateCatalog: Bool,
        isExternalRefresh: Bool = false
    ) async -> Set<DomainAgentSessionLinkEndpointIdentity> {
        guard !endpoints.isEmpty, !bridge.isFrozenForTermination, let host = bridge.host else { return [] }
        var needsFollowUp: Set<DomainAgentSessionLinkEndpointIdentity> = []
        var mixedSessionIDsNeedingCatalogRefresh: Set<UUID> = []
        for endpoint in endpoints {
            guard !bridge.isFrozenForTermination, bridge.host === host else { return [] }
            var blocked = blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge)
            var queriedPeers = bridge.passiveNoticesByObserver[endpoint]?.trackedCommunicationPeerEndpoints(
                nowMonotonic: bridge.monotonicNow()
            ) ?? []
            var resolvedInputs: DomainAgentSessionLinkAuthority.PromptInventoryInputs?
            for attempt in 0 ..< 3 {
                let fetched = await bridge.authority.promptInventoryInputs(
                    for: endpoint,
                    communicationPageLimit: AgentSessionLinkPrompts.maximumPromptConnectionRows,
                    trackedPeerEndpoints: queriedPeers,
                    excludingReferences: blocked
                )
                guard !bridge.isFrozenForTermination, bridge.host === host else { return [] }
                let effectiveComm = fetched.communication
                let stamp = SurfaceStamp(
                    revision: effectiveComm.revision,
                    isAvailable: effectiveComm.isAvailable,
                    hasActivePeers: (effectiveComm.page?.eligiblePeerCount ?? 0) > 0,
                    blockedCount: blocked.count
                )
                if invalidateCatalog, bridge.lastPublishedCommunicationSurfaceByEndpoint[endpoint] != stamp {
                    bridge.lastPublishedCommunicationSurfaceByEndpoint[endpoint] = stamp
                    // An active outbound Manage grant already exposes the `.full` catalog surface;
                    // a peer-communication readiness toggle does not change its advertised tools
                    // and must not spuriously bump the run catalog watermark of an in-flight offer.
                    if !fetched.hasFullOutboundManageSurface {
                        await bridge.toolAdvertisementInvalidator(endpoint.sessionID)
                        guard !bridge.isFrozenForTermination, bridge.host === host else { return [] }
                    }
                }
                let check = evaluatePostAwaitCommunication(
                    bridge: bridge,
                    endpoint: endpoint,
                    snapshot: effectiveComm,
                    queriedPeers: queriedPeers,
                    blockedBefore: blocked,
                    authorityRevision: fetched.outbound.authorityRevision
                )
                if !check.isStale {
                    resolvedInputs = fetched
                    break
                }
                blocked = check.blockedNow
                queriedPeers = check.trackedNow
                if attempt == 2 {
                    needsFollowUp.insert(endpoint)
                }
            }
            guard let inputs = resolvedInputs else { continue }
            let effectiveComm = inputs.communication
            if let floor = publishedCommunicationRevision(for: endpoint, bridge: bridge),
               effectiveComm.revision < floor.communicationRevision
               || inputs.outbound.authorityRevision < floor.authorityRevision
            {
                needsFollowUp.insert(endpoint)
                continue
            }
            recordPublishedCommunicationRevision(
                communicationRevision: effectiveComm.revision,
                authorityRevision: inputs.outbound.authorityRevision,
                for: endpoint,
                bridge: bridge
            )
            let previousMessagesPeers = bridge.cachedMessagesPeersByEndpoint[endpoint] ?? []
            let messagesPeersChanged = previousMessagesPeers != inputs.messagesPeers
            if messagesPeersChanged {
                bridge.communicationRevisionStore.unpublishedDirtyEndpoints.insert(endpoint)
            }
            let needsMixedRetry = bridge.communicationRevisionStore.pendingMixedRetryEndpoints.contains(endpoint)
            let hasUnpublishedDirty = isExternalRefresh
                && bridge.communicationRevisionStore.unpublishedDirtyEndpoints.contains(endpoint)
            if inputs.messagesPeers.isEmpty {
                bridge.cachedMessagesPeersByEndpoint.removeValue(forKey: endpoint)
            } else {
                bridge.cachedMessagesPeersByEndpoint[endpoint] = inputs.messagesPeers
            }
            guard let currentCandidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else {
                bridge.communicationRevisionStore.pendingMixedRetryEndpoints.remove(endpoint)
                bridge.communicationRevisionStore.unpublishedDirtyEndpoints.remove(endpoint)
                resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
                continue
            }
            var lookupIDs = Set(inputs.outbound.items.map(\.targetSessionID))
            if let page = effectiveComm.page {
                lookupIDs.formUnion(page.items.map(\.endpoint.sessionID))
            }
            if messagesPeersChanged || needsMixedRetry || hasUnpublishedDirty {
                lookupIDs.formUnion(inputs.messagesPeers.map(\.peerEndpoint.sessionID))
            }
            let candidatesByID = lookupIDs.isEmpty
                ? [:]
                : host.agentSessionLinkCandidates(forSessionIDs: lookupIDs, includeLocation: false)
            let flatCandidates = candidatesByID.values.flatMap(\.self)
            let inventory = promptInventory(
                outbound: inputs.outbound,
                communication: effectiveComm,
                host: host,
                freshCandidatesBySessionID: candidatesByID,
                freshCandidates: flatCandidates,
                excludedRestoredReferences: blocked
            )
            host.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)
            if messagesPeersChanged || needsMixedRetry || hasUnpublishedDirty {
                let needsCatalogRefresh = inputs.hasObservationOrNoticeProjection
                    || bridge.menuCatalog?.endpoints.contains(endpoint) == true
                    || bridge.knownObserverEndpoints.contains(endpoint)
                    || bridge.knownTargetEndpoints.contains(endpoint)
                if needsCatalogRefresh {
                    // Carry the shared cross-path retry budget when bouncing back solely for a
                    // dropped mixed retry; real peer changes and stable external dirty repairs
                    // always enqueue a catalog refresh.
                    if messagesPeersChanged || hasUnpublishedDirty || consumeCrossPathRetryBudget(for: endpoint, bridge: bridge) {
                        mixedSessionIDsNeedingCatalogRefresh.insert(endpoint.sessionID)
                    }
                } else {
                    let candidatesByEndpoint = Dictionary(
                        flatCandidates.map { ($0.domainEndpoint, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    var props = AgentMonitorPillProps(
                        sessionID: endpoint.sessionID,
                        endpoint: endpoint,
                        outbound: [],
                        inbound: [],
                        recentNotices: [],
                        canAddReason: AgentSessionLinkEndpointEligibility.addDisabledReason(
                            currentCandidate.eligibilityInput,
                            roleAllowsOutboundMonitoring: currentCandidate.roleAllowsOutboundMonitoring
                        ),
                        autoWakeOnUpdatesEnabled: host.agentSessionLinkAutoWakeOnUpdatesEnabled(for: currentCandidate),
                        autoWakeTargetSessionIDs: host.agentSessionLinkAutoWakeTargetSessionIDs(for: currentCandidate),
                        autoWakeUnavailableReason: AgentSessionLinkRuntimeBridge.autoWakeUnavailableReason(
                            for: currentCandidate,
                            isFrozenForTermination: bridge.isFrozenForTermination
                        )
                    )
                    props.readOnlyAutoApprovalEnabled = bridge.isReadOnlyAutoApprovalEnabled(for: endpoint)
                    props.selfDisplayName = currentCandidate.resolvedDisplayName
                    props.messagesPeers = messagesPeerProps(
                        peers: inputs.messagesPeers,
                        candidatesByEndpoint: candidatesByEndpoint,
                        host: host
                    )
                    host.agentSessionLinkPublishProjection(props, to: endpoint)
                    bridge.communicationRevisionStore.pendingMixedRetryEndpoints.remove(endpoint)
                    bridge.communicationRevisionStore.unpublishedDirtyEndpoints.remove(endpoint)
                    resetCrossPathRetryBudget(for: endpoint, bridge: bridge)
                }
            }

            // Reconcile an already-active passive reducer (e.g. from observation or a queued peer
            // message) using the exact same verified coherent snapshot, without allocating reducers
            // for idle Messages-only pairs.
            if var notices = bridge.passiveNoticesByObserver[endpoint] {
                let commPeers = effectiveComm.peers.compactMap { peer -> AgentSessionLinkPassiveStatusNotices.CommunicationPeer? in
                    let allowed = peer.references.filter { !blocked.contains($0) }
                    guard !allowed.isEmpty else { return nil }
                    return AgentSessionLinkPassiveStatusNotices.CommunicationPeer(
                        endpoint: peer.endpoint,
                        references: allowed,
                        membershipGeneration: peer.membershipGeneration
                    )
                }
                let hasActivePeers = (effectiveComm.page?.eligiblePeerCount ?? 0) > 0
                let commDeliverable = AgentSessionLinkRuntimeBridge.communicationDeliveryIsPermitted(for: currentCandidate)
                    && bridge.communicationToolEnabled()
                    && !host.agentSessionLinkIsExcludedFromOverseerMessages(for: currentCandidate.domainEndpoint)
                    && !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: currentCandidate.sessionID)
                    && effectiveComm.isAvailable
                    && hasActivePeers
                let previousSnapshot = notices.snapshot
                notices.reconcileCommunication(
                    communicationPeers: commPeers,
                    communicationRevision: effectiveComm.revision,
                    communicationDeliverable: commDeliverable,
                    communicationAvailable: effectiveComm.isAvailable,
                    hasActiveCommunicationPeers: hasActivePeers,
                    queriedCommunicationPeers: queriedPeers,
                    excludedReferences: blocked,
                    nowMonotonic: bridge.monotonicNow()
                )
                let nextSnapshot = notices.snapshot
                if notices.isEnabled {
                    bridge.passiveNoticesByObserver[endpoint] = notices
                } else {
                    bridge.passiveNoticesByObserver.removeValue(forKey: endpoint)
                }
                if nextSnapshot != previousSnapshot {
                    host.agentSessionLinkPublishPassiveStatusNotices(nextSnapshot, to: endpoint)
                }
            }
        }
        if !mixedSessionIDsNeedingCatalogRefresh.isEmpty, !bridge.isFrozenForTermination {
            _ = bridge.enqueueProjectionRefresh(.sessions(mixedSessionIDsNeedingCatalogRefresh))
        }
        return needsFollowUp
    }

    /// Live paged peer list for `agent_session_link(op=list, view=peers)`.
    /// Reauthorizes every page without mutating prompts, consuming messages, or marking status seen.
    /// Synchronously fences readiness, exact revision, scope freshness, restoration, and every page
    /// row's membership/grant fences before returning the response.
    static func listPeers(
        bridge: AgentSessionLinkRuntimeBridge,
        for callerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        offset: Int,
        limit: Int
    ) async -> PeerListResult {
        guard !bridge.isFrozenForTermination else { return .shuttingDown }
        guard let host = bridge.host, bridge.communicationToolEnabled(),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: callerEndpoint.sessionID)
        else { return .unavailable }
        let callerMatches = host.agentSessionLinkCandidates(
            forSessionIDs: [callerEndpoint.sessionID], includeLocation: false
        )[callerEndpoint.sessionID] ?? []
        guard callerMatches.count == 1,
              callerMatches[0].domainEndpoint == callerEndpoint,
              !host.agentSessionLinkIsExcludedFromOverseerMessages(for: callerEndpoint),
              AgentSessionLinkEndpointResolver.communicationEndpoint(
                  sessionID: callerEndpoint.sessionID,
                  candidates: callerMatches,
                  toolEnabled: true,
                  computerUseActive: false
              ) == callerEndpoint
        else { return .unavailable }

        let blockedBefore = blockedRestoredReferences(for: callerEndpoint.sessionID, bridge: bridge)
        guard let (page, pageProof) = await bridge.authority.communicationPageWithProof(
            for: callerEndpoint,
            offset: offset,
            limit: limit,
            excludingReferences: blockedBefore
        ) else {
            return bridge.isFrozenForTermination ? .shuttingDown : .unavailable
        }
        #if DEBUG
            await bridge.test_afterListPeersAuthorityRead?()
        #endif
        guard !bridge.isFrozenForTermination, bridge.host === host else { return .shuttingDown }
        guard page.eligiblePeerCount > 0 else { return .unavailable }

        // Re-verify caller, restoration gate, exact page peer bindings, and synchronous page proof.
        var lookupIDs = Set(page.items.map(\.endpoint.sessionID))
        lookupIDs.insert(callerEndpoint.sessionID)
        let freshByID = host.agentSessionLinkCandidates(forSessionIDs: lookupIDs, includeLocation: false)
        let recheckedCaller = freshByID[callerEndpoint.sessionID] ?? []
        let blockedAfter = blockedRestoredReferences(for: callerEndpoint.sessionID, bridge: bridge)
        guard recheckedCaller.count == 1,
              recheckedCaller[0].domainEndpoint == callerEndpoint,
              bridge.communicationToolEnabled(),
              !host.agentSessionLinkIsExcludedFromOverseerMessages(for: callerEndpoint),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: callerEndpoint.sessionID),
              blockedAfter == blockedBefore,
              let rows = buildConnectionItems(from: page, host: host, freshCandidatesBySessionID: freshByID),
              let validatedRows = try? pageProof.withValidatedPage({ rows })
        else { return .unavailable }

        return .success(
            communicationRevision: page.communicationRevision,
            eligiblePeerCount: page.eligiblePeerCount,
            items: validatedRows
        )
    }

    /// Enqueues one attributed peer message (`op=message`) under exact pinned communication proof.
    /// Shares the recipient's single queue, per-sender slot, 10s monotonic spacing, and 8-msg/128KB caps.
    /// Strictly O(1) inside locks (zero hub neighbor walks or sorting under lock) and publishes every
    /// committed state delta outside all locks.
    static func sendPeerMessage(
        bridge: AgentSessionLinkRuntimeBridge,
        senderEndpoint: DomainAgentSessionLinkEndpointIdentity,
        destinationSessionID: UUID,
        message: String,
        originIsCurrent: @AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) -> Bool
    ) async -> PeerMessageDisposition {
        guard !bridge.isFrozenForTermination else { return .shuttingDown }
        guard senderEndpoint.sessionID != destinationSessionID, let host = bridge.host else { return .unavailable }

        func verifyBothEndpoints(expectedRecipient: DomainAgentSessionLinkEndpointIdentity?) -> (
            sender: AgentSessionLinkEndpointCandidate,
            recipient: AgentSessionLinkEndpointCandidate
        )? {
            guard !bridge.isFrozenForTermination,
                  bridge.communicationToolEnabled(),
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: senderEndpoint.sessionID),
                  !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: destinationSessionID)
            else { return nil }
            let lookup = host.agentSessionLinkCandidates(
                forSessionIDs: [senderEndpoint.sessionID, destinationSessionID],
                includeLocation: false
            )
            let senderMatches = lookup[senderEndpoint.sessionID] ?? []
            let recipientMatches = lookup[destinationSessionID] ?? []
            guard senderMatches.count == 1,
                  recipientMatches.count == 1,
                  senderMatches[0].domainEndpoint == senderEndpoint,
                  expectedRecipient == nil || recipientMatches[0].domainEndpoint == expectedRecipient,
                  !host.agentSessionLinkIsExcludedFromOverseerMessages(for: senderEndpoint),
                  !host.agentSessionLinkIsExcludedFromOverseerMessages(for: recipientMatches[0].domainEndpoint),
                  AgentSessionLinkEndpointResolver.communicationEndpoint(
                      sessionID: senderEndpoint.sessionID,
                      candidates: senderMatches,
                      toolEnabled: true,
                      computerUseActive: false
                  ) == senderEndpoint,
                  AgentSessionLinkEndpointResolver.communicationEndpoint(
                      sessionID: destinationSessionID,
                      candidates: recipientMatches,
                      toolEnabled: true,
                      computerUseActive: false
                  ) == recipientMatches[0].domainEndpoint
            else { return nil }
            return (senderMatches[0], recipientMatches[0])
        }

        guard verifyBothEndpoints(expectedRecipient: nil) != nil else { return .unavailable }
        let blocked = blockedRestoredReferences(
            forPair: senderEndpoint.sessionID,
            destinationSessionID,
            bridge: bridge
        )
        guard let finalProof = await bridge.authority.communicationProof(
            sender: senderEndpoint,
            destinationSessionID: destinationSessionID,
            excludingReferences: blocked
        ) else {
            return bridge.isFrozenForTermination ? .shuttingDown : .unavailable
        }
        #if DEBUG
            if let hook = test_afterSendPeerMessageProof {
                await hook(finalProof)
            }
        #endif

        // No `await` below this line: verify origin, endpoints, restoration gate, Computer Use wall,
        // live proof, capacity/spacing, and enqueue synchronously in O(1), then snapshot & publish
        // outside every lock.
        guard !Task.isCancelled,
              !bridge.isFrozenForTermination,
              bridge.host === host,
              originIsCurrent(senderEndpoint),
              bridge.restorationAllowsDelivery(finalProof.reference),
              let verified = verifyBothEndpoints(expectedRecipient: finalProof.recipient),
              AgentSessionLinkRuntimeBridge.communicationDeliveryIsPermitted(for: verified.recipient)
        else { return .unavailable }

        let queuedAt = bridge.now()
        let monotonic = bridge.monotonicNow()
        // Prune expired spacing + idle peer keys strictly OUTSIDE locks before the next insertion
        // so send/ack cycles without projection refreshes never grow the peer dictionary.
        let didPrune = bridge.passiveNoticesByObserver[finalProof.recipient]?.pruneExpiredMessageSpacingOutsideLock(
            nowMonotonic: monotonic
        ) ?? false
        var didMutate = false
        let enqueueResult: AgentSessionLinkPassiveStatusNotices.OverseerMessageEnqueueResult? = try? finalProof.withLiveProof {
            let body: () -> AgentSessionLinkPassiveStatusNotices.OverseerMessageEnqueueResult = {
                if bridge.passiveNoticesByObserver[finalProof.recipient] != nil {
                    let outcome = bridge.passiveNoticesByObserver[finalProof.recipient]!.enqueuePeerMessageSynchronously(
                        proof: finalProof,
                        communicationRevision: finalProof.communicationRevision,
                        body: message,
                        queuedAt: queuedAt,
                        nowMonotonic: monotonic
                    )
                    didMutate = outcome.mutated
                    return outcome.result
                }
                var notices = AgentSessionLinkPassiveStatusNotices(observerEndpoint: finalProof.recipient)
                let outcome = notices.enqueuePeerMessageSynchronously(
                    proof: finalProof,
                    communicationRevision: finalProof.communicationRevision,
                    body: message,
                    queuedAt: queuedAt,
                    nowMonotonic: monotonic
                )
                if outcome.result == .accepted {
                    bridge.passiveNoticesByObserver[finalProof.recipient] = notices
                    didMutate = outcome.mutated
                }
                return outcome.result
            }
            #if DEBUG
                return AgentSessionLinkPassiveStatusNotices.test_withProofLockScope(body)
            #else
                return body()
            #endif
        }

        if didMutate || didPrune, bridge.passiveNoticesByObserver[finalProof.recipient] != nil {
            bridge.passiveNoticesByObserver[finalProof.recipient]!.prepareSnapshotOutsideLock(nowMonotonic: monotonic)
            let updatedSnapshot = bridge.passiveNoticesByObserver[finalProof.recipient]!.snapshot
            bridge.publishPassiveNotices(updatedSnapshot, to: finalProof.recipient)
        }
        switch enqueueResult {
        case .accepted:
            return .accepted
        case .messagePending:
            return .messagePending
        case .rateLimited:
            return .rateLimited
        case .queueFull:
            return .messageQueueFull
        case .unavailable, nil:
            return .unavailable
        }
    }

    /// Proves a queued message's exact pinned authority (`.overseer` or `.peer`) before handoff.
    static func proveMessageLinkActive(
        bridge: AgentSessionLinkRuntimeBridge,
        _ message: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent
    ) async -> DomainAgentSessionLinkMessageProof? {
        guard !bridge.isFrozenForTermination,
              bridge.restorationAllowsDelivery(message.reference)
        else { return nil }
        let proof: DomainAgentSessionLinkMessageProof?
        switch message.kind {
        case .overseer:
            proof = await bridge.authority.overseerMessageWithdrawal(
                observer: message.observerEndpoint,
                reference: message.reference,
                source: message.sourceEndpoint
            ).map { .overseer($0) }
        case .peer:
            guard let direction = message.proofDirection,
                  let membershipGeneration = message.membershipGeneration
            else { return nil }
            // `bridge.restorationAllowsDelivery(message.reference)` already verified this exact
            // reference in O(1) before and after the authority hop.
            proof = await bridge.authority.communicationProof(
                forReference: message.reference,
                direction: direction,
                membershipGeneration: membershipGeneration,
                sender: message.sourceEndpoint,
                recipient: message.observerEndpoint,
                excludingReferences: []
            ).map { .communication($0) }
        }
        guard !bridge.isFrozenForTermination,
              bridge.restorationAllowsDelivery(message.reference)
        else { return nil }
        return proof
    }

    static func proveMembership(
        bridge: AgentSessionLinkRuntimeBridge,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        membership: AgentSessionLinkOutboundPromptClaim.MembershipComponent
    ) async -> DomainAgentSessionLinkMembershipProof? {
        guard !bridge.isFrozenForTermination,
              membership.kind == .inventory,
              restorationAllowsMembership(bridge: bridge, endpoint: endpoint, membership: membership)
        else { return nil }
        let blockedBefore = blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge)
        let proof = await bridge.authority.membershipProof(
            for: endpoint,
            outboundLinkSetRevision: membership.linkSetRevision,
            communicationRevision: membership.communicationRevision,
            requiresOutbound: membership.hasOutboundLinks,
            requiresConnections: membership.hasConnections,
            renderedPeerSessionIDs: membership.renderedPeerSessionIDs,
            renderedOutboundReferences: membership.renderedOutboundReferences,
            excludingReferences: blockedBefore
        )
        guard !bridge.isFrozenForTermination,
              blockedRestoredReferences(for: endpoint.sessionID, bridge: bridge) == blockedBefore,
              restorationAllowsMembership(bridge: bridge, endpoint: endpoint, membership: membership)
        else { return nil }
        return proof
    }

    static func proveLocalInputReadAuthorizations(
        bridge: AgentSessionLinkRuntimeBridge,
        _ decoration: AgentSessionLinkLocalInputDecoration,
        observer: DomainAgentSessionLinkEndpointIdentity
    ) async -> [DomainAgentSessionLinkCommitAuthorization]? {
        guard !bridge.isFrozenForTermination else { return nil }
        let requirements = decoration.requirements.map {
            DomainAgentSessionReadDisclosureRequirement(
                observer: observer,
                target: $0.offer.range.target,
                reference: $0.offer.range.reference
            )
        }
        return await bridge.authority.readDisclosureAuthorizations(requirements)
    }

    static func activateRestoredMessages(
        bridge: AgentSessionLinkRuntimeBridge,
        _ edit: DomainAgentSessionLinkPairReservation,
        reservation: DomainAgentSessionLinkPendingReservation,
        pair: AgentSessionOversightIntent,
        proof: AgentSessionOversightRestorationProof,
        fence: AgentSessionLinkRuntimeBridge.PairFence
    ) async -> AgentSessionLinkRuntimeBridge.EstablishmentResult {
        let reference = AgentSessionLinkRuntimeBridge.reference(for: reservation)
        let failure = AgentSessionLinkRuntimeBridge.EstablishmentResult(outcome: .failed(.rebinding))
        guard await bridge.pairFenceIsCurrent(fence, pair: pair),
              bridge.liveCandidatesStillMatch(proof, pair: pair),
              bridge.bookkeepingByReference[reference] != nil
        else {
            await bridge.authority.abandonPairEdit(edit)
            bridge.bookkeepingByReference.removeValue(forKey: reference)
            return failure
        }
        let firstHold = bridge.host?.agentSessionLinkWithholdPromptInventory(for: reservation.observer)
        let secondHold = bridge.host?.agentSessionLinkWithholdPromptInventory(for: reservation.target)
        var holdsReleased = false
        func releaseHolds(publishingFresh: Bool) async {
            guard !holdsReleased else { return }
            holdsReleased = true
            guard let host = bridge.host else { return }
            if publishingFresh, !bridge.isFrozenForTermination {
                if firstHold != nil {
                    let firstInv = await buildPromptInventory(bridge: bridge, for: reservation.observer)
                    host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: reservation.observer, publishing: firstInv)
                }
                if secondHold != nil {
                    let secondInv = await buildPromptInventory(bridge: bridge, for: reservation.target)
                    host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: reservation.target, publishing: secondInv)
                }
            } else {
                host.agentSessionLinkReleasePromptInventoryHold(firstHold, for: reservation.observer, publishing: nil)
                host.agentSessionLinkReleasePromptInventoryHold(secondHold, for: reservation.target, publishing: nil)
            }
        }
        func rollbackAndRefresh() async {
            // Release holds with freshly built inventories (never restoring stale retracted
            // inventory over concurrent unlinks dropped while held), then refresh both endpoints.
            await releaseHolds(publishingFresh: true)
            await refreshCommunicationProjection(bridge: bridge, for: [reservation.observer, reservation.target])
            await bridge.requestProjectionRefresh(.sessions([pair.observerSessionID, pair.targetSessionID]))
        }
        #if DEBUG
            await test_beforeRestoredMessagesCommit?()
        #endif
        do {
            _ = try await bridge.authority.commitPairEdit(edit)
        } catch {
            bridge.bookkeepingByReference.removeValue(forKey: reference)
            await rollbackAndRefresh()
            return failure
        }
        guard bridge.bookkeepingByReference[reference] != nil else {
            await bridge.revoke(reference: reference, settlesDurableIntent: false)
            await rollbackAndRefresh()
            return failure
        }
        // Invalidate both endpoints' tool catalogs and refresh eligibility while prompt holds are
        // still held, then verify all final pair fences before publishing the restored link.
        await bridge.invalidateToolAdvertisement(forObserverSession: reservation.observer.sessionID)
        await bridge.invalidateToolAdvertisement(forObserverSession: reservation.target.sessionID)
        await bridge.refreshCommunicationEligibility(for: [pair.observerSessionID, pair.targetSessionID])
        guard await bridge.intentStore?.linkPairAssertions(pair) == fence.assertions,
              await bridge.authority.activeGrant(for: reference)?.level == .messages,
              !bridge.isFrozenForTermination,
              !bridge.isRetiringEndpoint(in: pair),
              bridge.liveCandidatesStillMatch(proof, pair: pair),
              bridge.communicationEndpointsMatch(fence.state),
              bridge.bookkeepingByReference[reference] != nil
        else {
            await bridge.revoke(reference: reference, settlesDurableIntent: false)
            await rollbackAndRefresh()
            return failure
        }
        bridge.knownMessagesEndpoints.formUnion([reservation.observer, reservation.target])
        await releaseHolds(publishingFresh: true)
        await refreshCommunicationProjection(bridge: bridge, for: [reservation.observer, reservation.target])
        return AgentSessionLinkRuntimeBridge.EstablishmentResult(
            outcome: .added(linkID: reference.linkID, targetSessionID: pair.targetSessionID),
            observerEndpoint: reservation.observer,
            targetEndpoint: reservation.target,
            reference: reference
        )
    }

    static func communicationEligibility(
        bridge: AgentSessionLinkRuntimeBridge,
        for ids: Set<UUID>
    ) -> [UUID: DomainAgentSessionLinkEndpointIdentity?] {
        guard let host = bridge.host else { return [:] }
        let candidates = host.agentSessionLinkCandidates(forSessionIDs: ids, includeLocation: false)
        let enabled = bridge.communicationToolEnabled()
        var changes: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
        for id in ids {
            let matches = candidates[id] ?? []
            let excluded = matches.count != 1 || host.agentSessionLinkIsExcludedFromOverseerMessages(for: matches[0].domainEndpoint)
            let endpoint = AgentSessionLinkEndpointResolver.communicationEndpoint(
                sessionID: id,
                candidates: matches,
                toolEnabled: enabled && !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: id),
                computerUseActive: excluded
            )
            // updateValue stores an explicit nil for loss of proof, not a missing delta.
            changes.updateValue(endpoint, forKey: id)
        }
        return changes
    }

    static func messagesPeerProps(
        inputs: DomainAgentSessionLinkEndpointProjectionInputs,
        candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate],
        host: (any AgentSessionLinkEndpointHost)?
    ) -> [AgentMonitorPillProps.MessagesPeer] {
        messagesPeerProps(peers: inputs.messagesPeers, candidatesByEndpoint: candidatesByEndpoint, host: host)
    }

    static func messagesPeerProps(
        peers: [DomainAgentSessionLinkMessagesPeer],
        candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate],
        host: (any AgentSessionLinkEndpointHost)?
    ) -> [AgentMonitorPillProps.MessagesPeer] {
        guard !peers.isEmpty else { return [] }
        let missingIDs = Set(peers.compactMap {
            candidatesByEndpoint[$0.peerEndpoint] == nil ? $0.peerEndpoint.sessionID : nil
        })
        let bySession = missingIDs.isEmpty ? [:] : (host?.agentSessionLinkCandidates(
            forSessionIDs: missingIDs, includeLocation: false
        ).compactMapValues { $0.first } ?? [:])
        return peers.map { item in
            let exact = candidatesByEndpoint[item.peerEndpoint]
            let fallback = bySession[item.peerEndpoint.sessionID]
            return AgentMonitorPillProps.MessagesPeer(
                linkID: item.linkID,
                generation: item.generation,
                peerSessionID: item.peerEndpoint.sessionID,
                peerEndpoint: item.peerEndpoint,
                linkCreatedAt: item.createdAt,
                displayName: exact?.resolvedDisplayName
                    ?? fallback?.resolvedDisplayName
                    ?? AgentMonitorSessionIDFormatter.short(item.peerEndpoint.sessionID),
                providerDisplayName: exact?.providerDisplayName ?? fallback?.providerDisplayName,
                locationLabel: exact?.locationLabel,
                isPeerAvailable: exact != nil
            )
        }
    }

    static func communicationAuditIDs(
        bridge: AgentSessionLinkRuntimeBridge,
        sessionID: UUID?
    ) -> Set<UUID> {
        guard !bridge.knownObserverEndpoints.isEmpty
            || !bridge.knownTargetEndpoints.isEmpty
            || !bridge.knownMessagesEndpoints.isEmpty
            || !bridge.pairEstablishmentBarriers.isEmpty
            || !bridge.establishmentTasks.isEmpty
        else { return [] }
        var ids: Set<UUID> = if let sessionID {
            [sessionID]
        } else {
            Set(bridge.knownRelationshipEndpoints.map(\.sessionID))
        }
        for pair in bridge.pairEstablishmentBarriers.keys {
            ids.insert(pair.observerSessionID)
            ids.insert(pair.targetSessionID)
        }
        for key in bridge.establishmentTasks.keys {
            ids.insert(key.pair.observerSessionID)
            ids.insert(key.pair.targetSessionID)
        }
        return ids
    }
}
