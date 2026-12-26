import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

@AgentSessionActor
extension AgentSessionLinkRuntimeBridge {
    /// Only for lifecycle sweeps. A neutral endpoint never enters either observation set.
    var knownRelationshipEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> {
        knownObserverEndpoints.union(knownTargetEndpoints).union(knownMessagesEndpoints.all)
    }

    func communicationEligibility(for ids: Set<UUID>) -> [UUID: DomainAgentSessionLinkEndpointIdentity?] {
        AgentSessionLinkPeerCommunication.communicationEligibility(bridge: self, for: ids)
    }

    func communicationAuditIDs(sessionID: UUID?) -> Set<UUID> {
        AgentSessionLinkPeerCommunication.communicationAuditIDs(bridge: self, sessionID: sessionID)
    }

    func refreshCommunicationEligibility(for ids: Set<UUID>) async {
        guard !ids.isEmpty, !isFrozenForTermination else { return }
        let sample = authority.communicationReadiness.sample(communicationEligibility(for: ids))
        let touched = await authority.applyCommunicationReadiness(sample)
        if !touched.isEmpty { await refreshCommunicationProjection(for: touched) }
    }

    func launchCoordinatorCommunicationReady(_ proof: AgentSessionOversightRestorationProof) -> Bool {
        communicationEndpointsMatch(proof.observerEndpoint, proof.targetEndpoint)
    }

    func communicationEndpointsMatch(_ state: DomainAgentSessionLinkPairState) -> Bool {
        communicationEndpointsMatch(state.first, state.second)
    }

    private func communicationEndpointsMatch(
        _ first: DomainAgentSessionLinkEndpointIdentity, _ second: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        let current = communicationEligibility(for: [first.sessionID, second.sessionID])
        return (current[first.sessionID] ?? nil) == first && (current[second.sessionID] ?? nil) == second
    }

    struct PairFence {
        let state: DomainAgentSessionLinkPairState
        var assertions: LinkPairAssertions?
    }

    func capturePairFence(
        _ pair: AgentSessionOversightIntent, observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) async -> PairFence? {
        await refreshCommunicationEligibility(for: [observer.sessionID, target.sessionID])
        guard let state = await authority.pairState(between: observer, and: target), !state.requiresRestrictionResolution else { return nil }
        return await PairFence(state: state, assertions: intentStore?.linkPairAssertions(pair))
    }

    func pairFenceIsCurrent(_ fence: PairFence, pair: AgentSessionOversightIntent) async -> Bool {
        guard await intentStore?.linkPairAssertions(pair) == fence.assertions,
              let current = await authority.pairState(between: fence.state.first, and: fence.state.second),
              !isFrozenForTermination, !isRetiringEndpoint(in: pair), Self.deletionRefusal(for: pair) == nil else { return false }
        if pair.level == .manage { return current.matchesManageFence(fence.state) }
        return current == fence.state && communicationEndpointsMatch(fence.state)
    }

    /// A Messages slot has no target record, observation, activity history or observer prompt.
    /// Still use the shared reservation bookkeeping so close/park and deletion own its exact token.
    func activateRestoredMessages(
        _ edit: DomainAgentSessionLinkPairReservation, reservation: DomainAgentSessionLinkPendingReservation,
        pair: AgentSessionOversightIntent, proof: AgentSessionOversightRestorationProof, fence: PairFence
    ) async -> EstablishmentResult {
        await AgentSessionLinkPeerCommunication.activateRestoredMessages(
            bridge: self, edit, reservation: reservation, pair: pair, proof: proof, fence: fence
        )
    }

    // MARK: - Peer discovery and bidirectional messaging

    typealias PeerListResult = AgentSessionLinkPeerCommunication.PeerListResult
    typealias PeerMessageDisposition = AgentSessionLinkPeerCommunication.PeerMessageDisposition

    func buildPromptInventory(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentSessionLinkPromptInventory? {
        await AgentSessionLinkPeerCommunication.buildPromptInventory(bridge: self, for: endpoint)
    }

    func listPeers(for callerEndpoint: DomainAgentSessionLinkEndpointIdentity, offset: Int, limit: Int) async -> PeerListResult {
        await AgentSessionLinkPeerCommunication.listPeers(bridge: self, for: callerEndpoint, offset: offset, limit: limit)
    }

    func sendPeerMessage(
        senderEndpoint: DomainAgentSessionLinkEndpointIdentity,
        destinationSessionID: UUID,
        message: String,
        originIsCurrent: @AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) -> Bool
    ) async -> PeerMessageDisposition {
        await AgentSessionLinkPeerCommunication.sendPeerMessage(
            bridge: self, senderEndpoint: senderEndpoint,
            destinationSessionID: destinationSessionID, message: message, originIsCurrent: originIsCurrent
        )
    }

    func proveMessageLinkActive(_ message: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent) async -> DomainAgentSessionLinkMessageProof? {
        await AgentSessionLinkPeerCommunication.proveMessageLinkActive(bridge: self, message)
    }

    func proveMembership(endpoint: DomainAgentSessionLinkEndpointIdentity, membership: AgentSessionLinkOutboundPromptClaim.MembershipComponent) async -> DomainAgentSessionLinkMembershipProof? {
        await AgentSessionLinkPeerCommunication.proveMembership(bridge: self, endpoint: endpoint, membership: membership)
    }

    func restorationAllowsMembership(endpoint: DomainAgentSessionLinkEndpointIdentity, membership: AgentSessionLinkOutboundPromptClaim.MembershipComponent) -> Bool {
        AgentSessionLinkPeerCommunication.restorationAllowsMembership(bridge: self, endpoint: endpoint, membership: membership)
    }

    func proveLocalInputReadAuthorizations(_ decoration: AgentSessionLinkLocalInputDecoration, observer: DomainAgentSessionLinkEndpointIdentity) async -> [DomainAgentSessionLinkCommitAuthorization]? {
        await AgentSessionLinkPeerCommunication.proveLocalInputReadAuthorizations(bridge: self, decoration, observer: observer)
    }
}
