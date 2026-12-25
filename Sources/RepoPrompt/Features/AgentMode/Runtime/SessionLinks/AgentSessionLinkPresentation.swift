import Combine
import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// Small `@MainActor` UI holder fed by plain-value pushes from `DelegationScopeRuntime`,
/// `BatchConfirmationCoordinator`, and `AgentSessionLinkRuntimeBridge`.
///
/// Views observe this holder instead of subscribing directly to runtime types, allowing
/// session and link runtimes to move off the main actor without carrying `ObservableObject`
/// or `@Published` state.
@MainActor
final class AgentSessionLinkPresentation: ObservableObject {
    struct ScopeSnapshot: Equatable {
        var availability: DelegationScopeRuntime.Availability
        var authorityUnavailableReason: String?
        var requests: [UUID: DelegationScopeRequest]
        var requestOrder: [UUID]
        var liveScopes: [DomainDelegationScopeRecord]
        var recentScopeEndings: [DelegationScopeRuntime.EndingSummary]
        var endingGranteeByScopeID: [UUID: UUID]
        var sessionWideApprovals: Set<UUID>
        var revision: UInt64
        var lastPersistenceOutcome: DelegationScopeWriteOutcome?
        var persistenceStatusMessage: String?
        var lastContinuityOperationID: UUID?
        var continuityRecoveryOffers: [DelegationScopeRecoveryOffer]
        var continuityRecoveryMessage: String?

        init(
            availability: DelegationScopeRuntime.Availability = .awaitingStore,
            authorityUnavailableReason: String? = nil,
            requests: [UUID: DelegationScopeRequest] = [:],
            requestOrder: [UUID] = [],
            liveScopes: [DomainDelegationScopeRecord] = [],
            recentScopeEndings: [DelegationScopeRuntime.EndingSummary] = [],
            endingGranteeByScopeID: [UUID: UUID] = [:],
            sessionWideApprovals: Set<UUID> = [],
            revision: UInt64 = 0,
            lastPersistenceOutcome: DelegationScopeWriteOutcome? = nil,
            persistenceStatusMessage: String? = nil,
            lastContinuityOperationID: UUID? = nil,
            continuityRecoveryOffers: [DelegationScopeRecoveryOffer] = [],
            continuityRecoveryMessage: String? = nil
        ) {
            self.availability = availability
            self.authorityUnavailableReason = authorityUnavailableReason
            self.requests = requests
            self.requestOrder = requestOrder
            self.liveScopes = liveScopes
            self.recentScopeEndings = recentScopeEndings
            self.endingGranteeByScopeID = endingGranteeByScopeID
            self.sessionWideApprovals = sessionWideApprovals
            self.revision = revision
            self.lastPersistenceOutcome = lastPersistenceOutcome
            self.persistenceStatusMessage = persistenceStatusMessage
            self.lastContinuityOperationID = lastContinuityOperationID
            self.continuityRecoveryOffers = continuityRecoveryOffers
            self.continuityRecoveryMessage = continuityRecoveryMessage
        }
    }

    struct ConfirmationSnapshot: Equatable {
        var confirmations: [UUID: PendingBatchConfirmation]
        var order: [UUID]

        init(
            confirmations: [UUID: PendingBatchConfirmation] = [:],
            order: [UUID] = []
        ) {
            self.confirmations = confirmations
            self.order = order
        }
    }

    struct LinkSnapshot: Equatable {
        var persistencePresentation: AgentSessionOversightPersistencePresentation
        var creatorNames: [UUID: String]
        var isFrozenForTermination: Bool

        init(
            persistencePresentation: AgentSessionOversightPersistencePresentation = .noDurableLayer,
            creatorNames: [UUID: String] = [:],
            isFrozenForTermination: Bool = false
        ) {
            self.persistencePresentation = persistencePresentation
            self.creatorNames = creatorNames
            self.isFrozenForTermination = isFrozenForTermination
        }
    }

    struct SidebarOversightSnapshot {
        var menuCatalog: DomainAgentSessionLinkPresentationSnapshot?
        var candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate]
        var laneProvenanceByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UUID]
        var laneCreatorLabelsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: String]
        var creatorNames: [UUID: String]
        var cachedMessagesPeersByEndpoint: [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkMessagesPeer]]
        var communicationRevisionFloorByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkCommunicationRevisionStore.Floor]
        var isFrozenForTermination: Bool
        var isMenuCatalogUnavailable: Bool

        init(
            menuCatalog: DomainAgentSessionLinkPresentationSnapshot? = nil,
            candidatesByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:],
            laneProvenanceByEndpoint: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:],
            laneCreatorLabelsByEndpoint: [DomainAgentSessionLinkEndpointIdentity: String] = [:],
            creatorNames: [UUID: String] = [:],
            cachedMessagesPeersByEndpoint: [DomainAgentSessionLinkEndpointIdentity: [DomainAgentSessionLinkMessagesPeer]] = [:],
            communicationRevisionFloorByEndpoint: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkCommunicationRevisionStore.Floor] = [:],
            isFrozenForTermination: Bool = false,
            isMenuCatalogUnavailable: Bool = false
        ) {
            self.menuCatalog = menuCatalog
            self.candidatesByEndpoint = candidatesByEndpoint
            self.laneProvenanceByEndpoint = laneProvenanceByEndpoint
            self.laneCreatorLabelsByEndpoint = laneCreatorLabelsByEndpoint
            self.creatorNames = creatorNames
            self.cachedMessagesPeersByEndpoint = cachedMessagesPeersByEndpoint
            self.communicationRevisionFloorByEndpoint = communicationRevisionFloorByEndpoint
            self.isFrozenForTermination = isFrozenForTermination
            self.isMenuCatalogUnavailable = isMenuCatalogUnavailable
        }
    }

    private struct SidebarObserverIndex {
        let authorityRevision: UInt64
        let eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity>
        let eligibleCountBySession: [UUID: Int]
    }

    @Published private(set) var scopeSnapshot: ScopeSnapshot
    @Published private(set) var confirmationSnapshot: ConfirmationSnapshot
    @Published private(set) var linkSnapshot: LinkSnapshot
    private(set) var sidebarOversightSnapshot: SidebarOversightSnapshot
    private var sidebarObserverIndex: SidebarObserverIndex?

    nonisolated init(
        scopeSnapshot: ScopeSnapshot = ScopeSnapshot(),
        confirmationSnapshot: ConfirmationSnapshot = ConfirmationSnapshot(),
        linkSnapshot: LinkSnapshot = LinkSnapshot(),
        sidebarOversightSnapshot: SidebarOversightSnapshot = SidebarOversightSnapshot()
    ) {
        _scopeSnapshot = Published(initialValue: scopeSnapshot)
        _confirmationSnapshot = Published(initialValue: confirmationSnapshot)
        _linkSnapshot = Published(initialValue: linkSnapshot)
        self.sidebarOversightSnapshot = sidebarOversightSnapshot
    }

    nonisolated func apply(scopeSnapshot: ScopeSnapshot) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { update(scopeSnapshot: scopeSnapshot) }
        } else {
            Task { await MainActor.run { self.update(scopeSnapshot: scopeSnapshot) } }
        }
    }

    nonisolated func apply(confirmationSnapshot: ConfirmationSnapshot) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { update(confirmationSnapshot: confirmationSnapshot) }
        } else {
            Task { await MainActor.run { self.update(confirmationSnapshot: confirmationSnapshot) } }
        }
    }

    nonisolated func apply(linkSnapshot: LinkSnapshot) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { update(linkSnapshot: linkSnapshot) }
        } else {
            Task { await MainActor.run { self.update(linkSnapshot: linkSnapshot) } }
        }
    }

    nonisolated func apply(sidebarOversightSnapshot: SidebarOversightSnapshot) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { update(sidebarOversightSnapshot: sidebarOversightSnapshot) }
        } else {
            Task { await MainActor.run { self.update(sidebarOversightSnapshot: sidebarOversightSnapshot) } }
        }
    }

    func update(scopeSnapshot: ScopeSnapshot) {
        guard self.scopeSnapshot != scopeSnapshot else { return }
        self.scopeSnapshot = scopeSnapshot
    }

    func update(confirmationSnapshot: ConfirmationSnapshot) {
        guard self.confirmationSnapshot != confirmationSnapshot else { return }
        self.confirmationSnapshot = confirmationSnapshot
    }

    func update(linkSnapshot: LinkSnapshot) {
        guard self.linkSnapshot != linkSnapshot else { return }
        self.linkSnapshot = linkSnapshot
    }

    func update(sidebarOversightSnapshot: SidebarOversightSnapshot) {
        self.sidebarOversightSnapshot = sidebarOversightSnapshot
        sidebarObserverIndex = nil
    }

    private func resolvedSidebarMenuInputs(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> DomainAgentSessionLinkEndpointProjectionInputs? {
        let snapshot = sidebarOversightSnapshot
        guard !snapshot.isMenuCatalogUnavailable,
              !snapshot.isFrozenForTermination,
              let catalog = snapshot.menuCatalog,
              snapshot.candidatesByEndpoint[endpoint] != nil
        else { return nil }
        if let existing = catalog.inputs[endpoint] {
            let communicationRevision = catalog.communicationSnapshots[endpoint]?.revision
                ?? existing.communication?.communicationRevision
            let isStale: Bool = if let floor = snapshot.communicationRevisionFloorByEndpoint[endpoint] {
                existing.outbound.authorityRevision < floor.authorityRevision
                    || (communicationRevision.map { $0 < floor.communicationRevision } ?? false)
            } else {
                false
            }
            if isStale {
                return DomainAgentSessionLinkEndpointProjectionInputs(
                    outbound: existing.outbound,
                    inbound: existing.inbound,
                    outboundTargetEndpoints: existing.outboundTargetEndpoints,
                    inboundObserverEndpoints: existing.inboundObserverEndpoints,
                    activeOutboundObserverEndpoints: existing.activeOutboundObserverEndpoints,
                    notices: existing.notices,
                    communication: existing.communication,
                    messagesPeers: snapshot.cachedMessagesPeersByEndpoint[endpoint] ?? []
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
            messagesPeers: snapshot.cachedMessagesPeersByEndpoint[endpoint] ?? []
        )
    }

    private func sidebarObservers(
        in catalog: DomainAgentSessionLinkPresentationSnapshot
    ) -> SidebarObserverIndex {
        if let index = sidebarObserverIndex, index.authorityRevision == catalog.authorityRevision {
            return index
        }
        var eligibleEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
        var eligibleCountBySession: [UUID: Int] = [:]
        for endpoint in catalog.activeOutboundObserverEndpoints {
            guard let candidate = sidebarOversightSnapshot.candidatesByEndpoint[endpoint],
                  AgentSessionLinkEndpointEligibility.addDisabledReason(
                      candidate.eligibilityInput,
                      roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
                  ) == nil
            else { continue }
            eligibleEndpoints.insert(endpoint)
            eligibleCountBySession[endpoint.sessionID, default: 0] += 1
        }
        let index = SidebarObserverIndex(
            authorityRevision: catalog.authorityRevision,
            eligibleEndpoints: eligibleEndpoints,
            eligibleCountBySession: eligibleCountBySession
        )
        sidebarObserverIndex = index
        return index
    }

    /// Lazy single-row oversight menu computed from the latest pushed value snapshot on `@MainActor`.
    func sidebarOversightMenu(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSidebarOversightMenuProps? {
        let snapshot = sidebarOversightSnapshot
        guard let inputs = resolvedSidebarMenuInputs(for: endpoint),
              let candidate = snapshot.candidatesByEndpoint[endpoint]
        else { return nil }
        let candidates = Array(snapshot.candidatesByEndpoint.values)
        let creatorID = snapshot.laneProvenanceByEndpoint[endpoint]
        let creatorFallback = creatorID.flatMap { id -> String? in
            if candidates.contains(where: { $0.sessionID == id }) { return nil }
            return snapshot.creatorNames[id] ?? snapshot.laneCreatorLabelsByEndpoint[endpoint]
        }
        return AgentSidebarOversightMenuProjection.make(
            target: candidate,
            inputs: inputs,
            candidates: candidates,
            createdByLabel: creatorFallback,
            creatorSessionID: creatorID
        )
    }

    /// Lazy closed-row summary computed from the latest pushed value snapshot on `@MainActor`.
    func sidebarOversightSummary(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSidebarOversightSummary? {
        let snapshot = sidebarOversightSnapshot
        guard let inputs = resolvedSidebarMenuInputs(for: endpoint),
              let candidate = snapshot.candidatesByEndpoint[endpoint]
        else { return nil }
        let linked = Set(inputs.inboundObserverEndpoints.values)
        let targetReason = AgentSessionLinkEndpointEligibility.targetResolveFailure(for: candidate)?.uiMessage
        var available = 0
        if targetReason == nil, let catalog = snapshot.menuCatalog {
            let observers = sidebarObservers(in: catalog)
            available = observers.eligibleEndpoints.count - observers.eligibleCountBySession[endpoint.sessionID, default: 0]
            for peer in linked where peer.sessionID != endpoint.sessionID && observers.eligibleEndpoints.contains(peer) {
                available -= 1
            }
        }
        let creatorID = snapshot.laneProvenanceByEndpoint[endpoint]
        let peerIDs = Set(inputs.inbound.items.map(\.observerSessionID))
            .union(inputs.outbound.items.map(\.targetSessionID))
            .union(creatorID.map { [$0] } ?? [])
        var peers: [UUID: AgentSessionLinkEndpointCandidate] = [:]
        for candidate in snapshot.candidatesByEndpoint.values where peerIDs.contains(candidate.sessionID) {
            if peers[candidate.sessionID] == nil {
                peers[candidate.sessionID] = candidate
            }
        }
        func name(_ exact: DomainAgentSessionLinkEndpointIdentity?, id: UUID, fallback: String?) -> String {
            exact.flatMap { snapshot.candidatesByEndpoint[$0]?.resolvedDisplayName }
                ?? peers[id]?.resolvedDisplayName
                ?? fallback
                ?? AgentMonitorSessionIDFormatter.short(id)
        }
        return AgentSidebarOversightSummary(
            linkedObserverCount: linked.count,
            availableObserverCount: available,
            inboundObserverNames: inputs.inbound.items.map {
                name(inputs.inboundObserverEndpoints[$0.linkID], id: $0.observerSessionID, fallback: $0.displayName)
            },
            inboundObserverSessionIDs: inputs.inbound.items.map(\.observerSessionID),
            outboundTargetNames: inputs.outbound.items.map {
                name(inputs.outboundTargetEndpoints[$0.linkID], id: $0.targetSessionID, fallback: $0.displayName)
            },
            createdByLabel: creatorID.flatMap {
                peers[$0]?.resolvedDisplayName ?? snapshot.creatorNames[$0] ?? snapshot.laneCreatorLabelsByEndpoint[endpoint]
            },
            creatorSessionID: creatorID,
            targetIneligibleReason: targetReason,
            observerIneligibleReason: AgentSessionLinkEndpointEligibility.addDisabledReason(
                candidate.eligibilityInput,
                roleAllowsOutboundMonitoring: candidate.roleAllowsOutboundMonitoring
            )
        )
    }

    func pendingRequests(forTab tabID: UUID, sessionID: UUID?) -> [DelegationScopeRequest] {
        guard let sessionID else { return [] }
        return scopeSnapshot.requestOrder.compactMap { scopeSnapshot.requests[$0] }.filter {
            $0.requesterTabID == tabID && $0.requesterSessionID == sessionID && $0.state == .pending
        }
    }

    func pendingConfirmations(forTab tabID: UUID, sessionID: UUID) -> [PendingBatchConfirmation] {
        confirmationSnapshot.order.compactMap { confirmationSnapshot.confirmations[$0] }.filter {
            $0.granteeTabID == tabID && $0.granteeSessionID == sessionID && $0.state == .pending
        }
    }

    func activeLiveScopes(at now: Date = Date()) -> [DomainDelegationScopeRecord] {
        guard scopeSnapshot.availability != .terminating else { return [] }
        return scopeSnapshot.liveScopes.filter { record in
            guard record.isActive else { return false }
            if let expiresAt = record.grant.guardrails.expiresAt, expiresAt <= now {
                return false
            }
            return true
        }
    }

    func endingGrantee(for scopeID: UUID) -> UUID? {
        scopeSnapshot.endingGranteeByScopeID[scopeID]
    }
}

extension AgentSessionLinkRuntimeBridge {
    /// Main-actor UI state holder shared with `delegationScopes` for scope/confirmation cards and
    /// link presentation state.
    var presentation: AgentSessionLinkPresentation {
        delegationScopes.presentation
    }

    func publishLinkPresentation() {
        presentation.apply(linkSnapshot: AgentSessionLinkPresentation.LinkSnapshot(
            persistencePresentation: persistencePresentation,
            creatorNames: creatorNames.snapshot,
            isFrozenForTermination: isFrozenForTermination
        ))
        syncSidebarOversightMetadataToPresentation()
    }

    func syncSidebarOversightMetadataToPresentation() {
        var snapshot = presentation.sidebarOversightSnapshot
        snapshot.menuCatalog = menuCatalog
        snapshot.creatorNames = creatorNames.snapshot
        snapshot.cachedMessagesPeersByEndpoint = cachedMessagesPeersByEndpoint
        snapshot.communicationRevisionFloorByEndpoint = communicationRevisionStore.byEndpoint
        snapshot.isFrozenForTermination = isFrozenForTermination
        #if DEBUG
            snapshot.isMenuCatalogUnavailable = test_menuCatalogUnavailable
        #else
            snapshot.isMenuCatalogUnavailable = false
        #endif
        if menuCatalog == nil {
            snapshot.candidatesByEndpoint.removeAll()
            snapshot.laneProvenanceByEndpoint.removeAll()
            snapshot.laneCreatorLabelsByEndpoint.removeAll()
        }
        presentation.apply(sidebarOversightSnapshot: snapshot)
    }

    func publishSidebarOversightPresentation(
        replacingCandidates candidates: [AgentSessionLinkEndpointCandidate]? = nil,
        mergingCandidates merged: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:],
        removingEndpoints removed: Set<DomainAgentSessionLinkEndpointIdentity> = []
    ) {
        var snapshot = presentation.sidebarOversightSnapshot
        let previousCandidates = snapshot.candidatesByEndpoint
        if let candidates {
            var next: [DomainAgentSessionLinkEndpointIdentity: AgentSessionLinkEndpointCandidate] = [:]
            next.reserveCapacity(candidates.count)
            for candidate in candidates {
                if let mergedCandidate = merged[candidate.domainEndpoint] {
                    next[candidate.domainEndpoint] = mergedCandidate
                } else if candidate.locationLabel == nil,
                          let existing = previousCandidates[candidate.domainEndpoint],
                          existing.locationLabel != nil
                {
                    var preserved = candidate
                    preserved.locationLabel = existing.locationLabel
                    next[candidate.domainEndpoint] = preserved
                } else {
                    next[candidate.domainEndpoint] = candidate
                }
            }
            for (endpoint, candidate) in merged where next[endpoint] == nil {
                next[endpoint] = candidate
            }
            snapshot.candidatesByEndpoint = next
        } else {
            for endpoint in removed {
                snapshot.candidatesByEndpoint.removeValue(forKey: endpoint)
                snapshot.laneProvenanceByEndpoint.removeValue(forKey: endpoint)
                snapshot.laneCreatorLabelsByEndpoint.removeValue(forKey: endpoint)
            }
            for (endpoint, candidate) in merged {
                if candidate.locationLabel == nil,
                   let existing = snapshot.candidatesByEndpoint[endpoint],
                   existing.locationLabel != nil
                {
                    var preserved = candidate
                    preserved.locationLabel = existing.locationLabel
                    snapshot.candidatesByEndpoint[endpoint] = preserved
                } else {
                    snapshot.candidatesByEndpoint[endpoint] = candidate
                }
            }
        }
        if let host {
            let liveSessionIDs = Set(snapshot.candidatesByEndpoint.values.map(\.sessionID))
            let knownCreatorNames = creatorNames.snapshot
            var provenance: [DomainAgentSessionLinkEndpointIdentity: UUID] = [:]
            var labels: [DomainAgentSessionLinkEndpointIdentity: String] = [:]
            for endpoint in snapshot.candidatesByEndpoint.keys {
                if let creatorID = host.agentSessionLinkLaneProvenance(for: endpoint) {
                    provenance[endpoint] = creatorID
                    if !liveSessionIDs.contains(creatorID),
                       knownCreatorNames[creatorID] == nil,
                       let label = host.agentSessionLinkLaneCreatorLabel(for: endpoint)
                    {
                        labels[endpoint] = label
                    }
                }
            }
            snapshot.laneProvenanceByEndpoint = provenance
            snapshot.laneCreatorLabelsByEndpoint = labels
        } else {
            snapshot.laneProvenanceByEndpoint.removeAll()
            snapshot.laneCreatorLabelsByEndpoint.removeAll()
        }
        snapshot.menuCatalog = menuCatalog
        snapshot.creatorNames = creatorNames.snapshot
        snapshot.cachedMessagesPeersByEndpoint = cachedMessagesPeersByEndpoint
        snapshot.communicationRevisionFloorByEndpoint = communicationRevisionStore.byEndpoint
        snapshot.isFrozenForTermination = isFrozenForTermination
        #if DEBUG
            snapshot.isMenuCatalogUnavailable = test_menuCatalogUnavailable
        #else
            snapshot.isMenuCatalogUnavailable = false
        #endif
        presentation.apply(sidebarOversightSnapshot: snapshot)
    }
}
