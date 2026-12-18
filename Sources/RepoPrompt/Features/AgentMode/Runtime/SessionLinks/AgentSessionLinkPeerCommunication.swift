import Foundation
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

/// Cohesive owner for bidirectional peer discovery (`list view=peers`), peer messaging
/// (`op=message`), communication-lane prompt/reducer projection, and synchronous handoff proofs.
@MainActor
enum AgentSessionLinkPeerCommunication {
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
        let bySessionID: [UUID: [AgentSessionLinkEndpointCandidate]]
        if let freshCandidatesBySessionID {
            bySessionID = freshCandidatesBySessionID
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
    /// authority snapshot. Stale peer bindings invalidate the connection list rather than skipping rows.
    static func promptInventory(
        outbound: DomainAgentSessionLinkInventory,
        communication: DomainAgentSessionLinkAuthority.CommunicationEndpointSnapshot?,
        host: AgentSessionLinkEndpointHost?,
        freshCandidatesBySessionID: [UUID: [AgentSessionLinkEndpointCandidate]],
        freshCandidates: [AgentSessionLinkEndpointCandidate]
    ) -> AgentSessionLinkPromptInventory {
        let bySessionID = Dictionary(grouping: freshCandidates, by: \.sessionID)
        let createdByYou: (UUID) -> Bool = { [weak host] targetID in
            guard let matches = bySessionID[targetID], matches.count == 1 else { return false }
            return host?.agentSessionLinkLaneProvenance(for: matches[0].domainEndpoint)
                == outbound.sessionID
        }
        let commRevision = communication?.revision ?? 0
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
                    references: $0.references
                )
            }
            return AgentSessionLinkPromptInventory(
                outbound,
                createdByYou: createdByYou,
                communicationRevision: commRevision,
                eligiblePeerCount: page.eligiblePeerCount,
                connections: connections,
                communicationPeers: commPeers
            )
        }
        return AgentSessionLinkPromptInventory(
            outbound,
            createdByYou: createdByYou,
            communicationRevision: commRevision,
            eligiblePeerCount: 0,
            connections: [],
            communicationPeers: []
        )
    }

    static func buildPromptInventory(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSessionLinkPromptInventory? {
        guard !bridge.isFrozenForTermination, let host = bridge.host else { return nil }
        let inputs = await bridge.authority.promptInventoryInputs(
            for: endpoint,
            communicationPageLimit: AgentSessionLinkPrompts.maximumPromptConnectionRows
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
            freshCandidates: flatCandidates
        )
    }

    /// Refreshes tool advertisement, prompt connection inventories, and any existing passive
    /// reducer for endpoints whose communication membership or eligibility changed — strictly
    /// O(endpoints.count), never entering the observation `presentationSnapshot` or menu lane.
    static func refreshCommunicationProjection(
        bridge: AgentSessionLinkRuntimeBridge,
        for endpoints: Set<DomainAgentSessionLinkEndpointIdentity>
    ) async {
        let ids = Set(endpoints.map(\.sessionID))
        for id in ids {
            await bridge.toolAdvertisementInvalidator(id)
        }
        guard !endpoints.isEmpty, !bridge.isFrozenForTermination, let host = bridge.host else { return }
        for endpoint in endpoints {
            guard !bridge.isFrozenForTermination, bridge.host === host else { return }
            guard let currentCandidate = host.agentSessionLinkCandidate(for: endpoint, includeLocation: false) else {
                continue
            }
            let inputs = await bridge.authority.promptInventoryInputs(
                for: endpoint,
                communicationPageLimit: AgentSessionLinkPrompts.maximumPromptConnectionRows
            )
            guard !bridge.isFrozenForTermination, bridge.host === host else { return }
            let effectiveComm = inputs.communication
            var lookupIDs = Set(inputs.outbound.items.map(\.targetSessionID))
            if let page = effectiveComm.page {
                lookupIDs.formUnion(page.items.map(\.endpoint.sessionID))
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
                freshCandidates: flatCandidates
            )
            host.agentSessionLinkPublishPromptInventory(inventory, to: endpoint)

            // Reconcile an already-active passive reducer (e.g. from observation or a queued peer
            // message) so revocations immediately withdraw pending messages, without allocating
            // reducers for idle Messages-only pairs.
            if var notices = bridge.passiveNoticesByObserver[endpoint] {
                let commPeers = effectiveComm.peers.map {
                    AgentSessionLinkPassiveStatusNotices.CommunicationPeer(
                        endpoint: $0.endpoint,
                        references: $0.references
                    )
                }
                let commDeliverable = AgentSessionLinkRuntimeBridge.communicationDeliveryIsPermitted(for: currentCandidate)
                    && bridge.communicationToolEnabled()
                    && !host.agentSessionLinkIsExcludedFromOverseerMessages(for: currentCandidate.domainEndpoint)
                    && !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: currentCandidate.sessionID)
                    && effectiveComm.page != nil
                let previousSnapshot = notices.snapshot
                notices.reconcileCommunication(
                    communicationPeers: commPeers,
                    communicationRevision: effectiveComm.revision,
                    communicationDeliverable: commDeliverable
                )
                if notices.snapshot != previousSnapshot {
                    if notices.isEnabled {
                        bridge.passiveNoticesByObserver[endpoint] = notices
                    } else {
                        bridge.passiveNoticesByObserver.removeValue(forKey: endpoint)
                    }
                    host.agentSessionLinkPublishPassiveStatusNotices(notices.snapshot, to: endpoint)
                }
            }
        }
    }

    /// Live paged peer list for `agent_session_link(op=list, view=peers)`.
    /// Reauthorizes every page without mutating prompts, consuming messages, or marking status seen.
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

        guard let page = await bridge.authority.communicationPage(for: callerEndpoint, offset: offset, limit: limit) else {
            return .unavailable
        }
        guard !bridge.isFrozenForTermination, bridge.host === host else { return .shuttingDown }
        guard page.eligiblePeerCount > 0 else { return .unavailable }

        // Re-verify caller and resolve ONLY the requested page's peers (`includeLocation: false`).
        var lookupIDs = Set(page.items.map(\.endpoint.sessionID))
        lookupIDs.insert(callerEndpoint.sessionID)
        let freshByID = host.agentSessionLinkCandidates(forSessionIDs: lookupIDs, includeLocation: false)
        let recheckedCaller = freshByID[callerEndpoint.sessionID] ?? []
        guard recheckedCaller.count == 1,
              recheckedCaller[0].domainEndpoint == callerEndpoint,
              bridge.communicationToolEnabled(),
              !host.agentSessionLinkIsExcludedFromOverseerMessages(for: callerEndpoint),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: callerEndpoint.sessionID),
              bridge.authority.communicationReadiness.permitsPage(callerEndpoint.sessionID),
              let rows = buildConnectionItems(from: page, host: host, freshCandidatesBySessionID: freshByID)
        else { return .unavailable }

        return .success(
            communicationRevision: page.communicationRevision,
            eligiblePeerCount: page.eligiblePeerCount,
            items: rows
        )
    }

    /// Enqueues one attributed peer message (`op=message`) under exact pinned communication proof.
    /// Shares the recipient's single queue, per-sender slot, 10s monotonic spacing, and 8-msg/128KB caps.
    static func sendPeerMessage(
        bridge: AgentSessionLinkRuntimeBridge,
        senderEndpoint: DomainAgentSessionLinkEndpointIdentity,
        destinationSessionID: UUID,
        message: String,
        originIsCurrent: @MainActor (DomainAgentSessionLinkEndpointIdentity) -> Bool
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
        guard let finalProof = await bridge.authority.communicationProof(
            sender: senderEndpoint,
            destinationSessionID: destinationSessionID
        ) else {
            return bridge.isFrozenForTermination ? .shuttingDown : .unavailable
        }
        let recipientComm = await bridge.authority.communicationSnapshot(for: finalProof.recipient, limit: 0)
        guard let finalPage = recipientComm.page else {
            return bridge.isFrozenForTermination ? .shuttingDown : .unavailable
        }

        // No `await` below this line: verify origin, endpoints, Computer Use wall, live proof,
        // capacity/spacing, and enqueue synchronously, then publish outside the lock.
        guard !Task.isCancelled,
              !bridge.isFrozenForTermination,
              bridge.host === host,
              originIsCurrent(senderEndpoint),
              let verified = verifyBothEndpoints(expectedRecipient: finalProof.recipient),
              AgentSessionLinkRuntimeBridge.communicationDeliveryIsPermitted(for: verified.recipient)
        else { return .unavailable }

        let commPeers = recipientComm.peers.map {
            AgentSessionLinkPassiveStatusNotices.CommunicationPeer(
                endpoint: $0.endpoint,
                references: $0.references
            )
        }
        let queuedAt = bridge.now()
        let monotonic = bridge.monotonicNow()
        var publishSnapshot: AgentSessionLinkPassiveStatusNotices.Snapshot?
        let enqueueResult: AgentSessionLinkPassiveStatusNotices.OverseerMessageEnqueueResult? = try? finalProof.withLiveProof {
            var notices = bridge.passiveNoticesByObserver[finalProof.recipient]
                ?? AgentSessionLinkPassiveStatusNotices(observerEndpoint: finalProof.recipient)
            if !notices.isEnabled {
                notices.enable(
                    samples: [],
                    linkSetRevision: 0,
                    deliverable: false,
                    communicationPeers: commPeers,
                    communicationRevision: finalPage.communicationRevision,
                    communicationDeliverable: true
                )
            } else {
                notices.reconcileCommunication(
                    communicationPeers: commPeers,
                    communicationRevision: finalPage.communicationRevision,
                    communicationDeliverable: true
                )
            }
            let previousQueueRevision = notices.snapshot.queueRevision
            let result = notices.enqueuePeerMessage(
                proof: finalProof,
                communicationRevision: finalPage.communicationRevision,
                body: message,
                queuedAt: queuedAt,
                nowMonotonic: monotonic
            )
            if result == .accepted {
                bridge.passiveNoticesByObserver[finalProof.recipient] = notices
                if notices.snapshot.queueRevision != previousQueueRevision {
                    publishSnapshot = notices.snapshot
                }
            } else if bridge.passiveNoticesByObserver[finalProof.recipient] != nil {
                bridge.passiveNoticesByObserver[finalProof.recipient] = notices
            }
            return result
        }

        if let publishSnapshot {
            bridge.publishPassiveNotices(publishSnapshot, to: finalProof.recipient)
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
        guard !bridge.isFrozenForTermination else { return nil }
        switch message.kind {
        case .overseer:
            return await bridge.authority.overseerMessageWithdrawal(
                observer: message.observerEndpoint,
                reference: message.reference,
                source: message.sourceEndpoint
            ).map { .overseer($0) }
        case .peer:
            guard let direction = message.proofDirection else { return nil }
            return await bridge.authority.communicationProof(
                forReference: message.reference,
                direction: direction,
                sender: message.sourceEndpoint,
                recipient: message.observerEndpoint
            ).map { .communication($0) }
        }
    }

    static func proveMembership(
        bridge: AgentSessionLinkRuntimeBridge,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        communicationRevision: UInt64,
        renderedPeerSessionIDs: [UUID]
    ) async -> DomainAgentSessionLinkMembershipProof? {
        guard !bridge.isFrozenForTermination else { return nil }
        return await bridge.authority.membershipProof(
            for: endpoint,
            communicationRevision: communicationRevision,
            renderedPeerSessionIDs: renderedPeerSessionIDs
        )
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
        func releaseHolds(publishing: Bool) async {
            guard !holdsReleased else { return }
            holdsReleased = true
            guard let host = bridge.host else { return }
            if publishing {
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
        do {
            _ = try await bridge.authority.commitPairEdit(edit)
        } catch {
            await releaseHolds(publishing: false)
            bridge.bookkeepingByReference.removeValue(forKey: reference)
            return failure
        }
        await bridge.refreshCommunicationEligibility(for: [pair.observerSessionID, pair.targetSessionID])
        guard bridge.bookkeepingByReference[reference] != nil else {
            await releaseHolds(publishing: false)
            await bridge.revoke(reference: reference, settlesDurableIntent: false)
            return failure
        }
        bridge.knownMessagesEndpoints.formUnion([reservation.observer, reservation.target])
        await releaseHolds(publishing: true)
        await refreshCommunicationProjection(bridge: bridge, for: [reservation.observer, reservation.target])
        guard await bridge.intentStore?.linkPairAssertions(pair) == fence.assertions,
              await bridge.authority.activeGrant(for: reference)?.level == .messages,
              !bridge.isFrozenForTermination,
              !bridge.isRetiringEndpoint(in: pair),
              bridge.liveCandidatesStillMatch(proof, pair: pair),
              bridge.communicationEndpointsMatch(fence.state),
              bridge.bookkeepingByReference[reference] != nil
        else {
            await bridge.revoke(reference: reference, settlesDurableIntent: false)
            return failure
        }
        return AgentSessionLinkRuntimeBridge.EstablishmentResult(
            outcome: .added(linkID: reference.linkID, targetSessionID: pair.targetSessionID),
            observerEndpoint: reservation.observer,
            targetEndpoint: reservation.target,
            reference: reference
        )
    }
}
