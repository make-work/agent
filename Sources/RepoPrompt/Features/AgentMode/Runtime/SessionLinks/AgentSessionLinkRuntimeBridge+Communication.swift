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

@MainActor
extension AgentSessionLinkRuntimeBridge {
    /// Only for lifecycle sweeps. A neutral endpoint never enters either observation set.
    var knownRelationshipEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> {
        knownObserverEndpoints.union(knownTargetEndpoints).union(knownMessagesEndpoints)
    }

    func communicationEligibility(for ids: Set<UUID>) -> [UUID: DomainAgentSessionLinkEndpointIdentity?] {
        guard let host else { return [:] }
        let candidates = host.agentSessionLinkCandidates(forSessionIDs: ids, includeLocation: false)
        let enabled = communicationToolEnabled()
        var changes: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
        for id in ids {
            let matches = candidates[id] ?? []
            let excluded = matches.count != 1 || host.agentSessionLinkIsExcludedFromOverseerMessages(for: matches[0].domainEndpoint)
            let endpoint = AgentSessionLinkEndpointResolver.communicationEndpoint(
                sessionID: id, candidates: matches,
                toolEnabled: enabled && !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: id),
                computerUseActive: excluded
            )
            // updateValue stores an explicit nil for loss of proof, not a missing delta.
            changes.updateValue(endpoint, forKey: id)
        }
        return changes
    }

    /// A reservation can already be active in the authority before it enters either
    /// known endpoint set. Include both sides even while a pair is awaiting its first hop.
    func communicationAuditIDs(sessionID: UUID?) -> Set<UUID> {
        guard !knownObserverEndpoints.isEmpty || !knownTargetEndpoints.isEmpty || !knownMessagesEndpoints.isEmpty
            || !pairEstablishmentBarriers.isEmpty || !establishmentTasks.isEmpty else { return [] }
        var ids: Set<UUID> = if let sessionID { [sessionID] } else { Set(knownRelationshipEndpoints.map(\.sessionID)) }
        for pair in pairEstablishmentBarriers.keys {
            ids.insert(pair.observerSessionID)
            ids.insert(pair.targetSessionID)
        }
        for key in establishmentTasks.keys {
            ids.insert(key.pair.observerSessionID)
            ids.insert(key.pair.targetSessionID)
        }
        return ids
    }

    func refreshCommunicationEligibility(for ids: Set<UUID>) async {
        guard !ids.isEmpty, !isFrozenForTermination else { return }
        let sample = authority.communicationReadiness.sample(communicationEligibility(for: ids))
        await authority.applyCommunicationReadiness(sample)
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
        let reference = Self.reference(for: reservation)
        let failure = EstablishmentResult(outcome: .failed(.rebinding))
        guard await pairFenceIsCurrent(fence, pair: pair), liveCandidatesStillMatch(proof, pair: pair),
              bookkeepingByReference[reference] != nil
        else {
            await authority.abandonPairEdit(edit)
            bookkeepingByReference.removeValue(forKey: reference)
            return failure
        }
        do {
            _ = try await authority.commitPairEdit(edit)
        } catch {
            bookkeepingByReference.removeValue(forKey: reference)
            return failure
        }
        await refreshCommunicationEligibility(for: [pair.observerSessionID, pair.targetSessionID])
        guard bookkeepingByReference[reference] != nil else {
            await revoke(reference: reference, settlesDurableIntent: false)
            return failure
        }
        knownMessagesEndpoints.formUnion([reservation.observer, reservation.target])
        await refreshCommunicationProjection(for: [reservation.observer, reservation.target])
        guard await intentStore?.linkPairAssertions(pair) == fence.assertions,
              await authority.activeGrant(for: reference)?.level == .messages,
              !isFrozenForTermination, !isRetiringEndpoint(in: pair), liveCandidatesStillMatch(proof, pair: pair),
              communicationEndpointsMatch(fence.state), bookkeepingByReference[reference] != nil
        else {
            await revoke(reference: reference, settlesDurableIntent: false)
            return failure
        }
        return EstablishmentResult(
            outcome: .added(linkID: reference.linkID, targetSessionID: pair.targetSessionID),
            observerEndpoint: reservation.observer, targetEndpoint: reservation.target, reference: reference
        )
    }
}
