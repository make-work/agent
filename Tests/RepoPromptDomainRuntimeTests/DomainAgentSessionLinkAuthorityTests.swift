import Foundation
@testable import RepoPromptDomainRuntime
import XCTest

final class DomainAgentSessionLinkAuthorityTests: XCTestCase {
    private enum FixtureError: Error {
        case reservationFailed
        case activationFailed
    }

    // MARK: - Directional contract

    func testNineDirectionalChoicesHaveIndependentOperationsAndOnePeer() async throws {
        typealias Level = DomainAgentSessionLinkLevel
        let levels: [Level] = [.messages, .observe, .manage]
        let operations: [DomainAgentSessionTargetOperation] = [
            .monitorPoll, .monitorWait, .monitorRead, .monitorCompact, .monitorSend, .monitorRespond, .monitorRetireLane
        ]
        for first in levels {
            for second in levels {
                let authority = makeAuthority()
                let a = makeEndpoint()
                let b = makeEndpoint(windowID: 2)
                await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
                let change = try await edit(authority, a, b, .confirm(first: first, second: second))
                let diagnostics = await authority.snapshot()
                let directions = [first, second].count(where: { $0 != .messages })
                XCTAssertEqual(diagnostics.activeLinkCount, max(1, directions))
                XCTAssertEqual(diagnostics.observedTargetCount, directions)
                XCTAssertEqual(change.activations.count, directions)
                for (caller, peer, own, other) in [(a, b, first, second), (b, a, second, first)] {
                    let projection = await authority.projectionInputs(forEndpoint: caller)
                    let page = try XCTUnwrap(projection.communication)
                    XCTAssertEqual(page.communicationRevision, 1)
                    XCTAssertEqual(page.eligiblePeerCount, 1)
                    XCTAssertEqual(page.items, [.init(endpoint: peer, yourLevel: own, peerLevel: other)])
                    XCTAssertEqual(projection.outbound.items.count, own == .messages ? 0 : 1)
                    XCTAssertEqual(projection.inbound.items.count, other == .messages ? 0 : 1)
                    let proof = await authority.communicationProof(sender: caller, destinationSessionID: peer.sessionID)
                    XCTAssertEqual(proof?.recipient, peer)
                    XCTAssertEqual(proof?.direction, other != .messages ? .recipient : own == .messages ? .pair : .sender)
                    let inverse = await authority.authorizeRequestAttention(requesterEndpoint: caller, liveEndpoints: [a, b])
                    XCTAssertEqual((try? inverse.get()) != nil, other != .messages)
                    let lane = await authority.hasLaneQualifyingLink(endpoint: caller)
                    XCTAssertEqual(lane, first == .manage || second == .manage)
                    for op in operations {
                        let result = await authority.authorize(operation: op, observerEndpoint: caller, targetSessionID: peer.sessionID)
                        let observing = op == .monitorPoll || op == .monitorWait || op == .monitorRead
                        XCTAssertEqual((try? result.get()) != nil, own == .manage || (own == .observe && observing), "\(own)/\(other): \(op)")
                    }
                }
            }
        }
    }

    func testRestrictedLegacyCapabilitiesDoNotBecomePeerChoices() async throws {
        typealias Capability = DomainAgentSessionLinkCapability
        let authority = makeAuthority()
        let a = makeEndpoint()
        let restrictions: [Set<Capability>] = [Capability.version1, [.poll], [.poll, .wait, .read]]
        let operations: [DomainAgentSessionTargetOperation] = [.monitorPoll, .monitorWait, .monitorRead, .monitorCompact, .monitorSend, .monitorRespond]
        for capabilities in restrictions {
            let b = makeEndpoint()
            await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
            let grant = try await activateLink(authority, observer: a, target: b, capabilities: capabilities)
            XCTAssertNil(grant.level)
            let projection = await authority.projectionInputs(forEndpoint: a)
            XCTAssertEqual(projection.outbound.items.first?.capabilities, capabilities)
            XCTAssertEqual(projection.communication?.communicationRevision, 0)
            let lane = await authority.hasLaneQualifyingLink(endpoint: b)
            XCTAssertTrue(lane)
            let proof = await authority.communicationProof(sender: b, destinationSessionID: a.sessionID)
            XCTAssertNil(proof)
            for op in operations {
                let result = await authority.authorize(operation: op, observerEndpoint: a, targetSessionID: b.sessionID)
                XCTAssertEqual((try? result.get()) != nil, try capabilities.contains(XCTUnwrap(op.requiredMonitorCapability)))
            }
            let mixed = await authority.reserveLink(observer: b, target: a)
            guard case .rejected = mixed else { return XCTFail("Mixed restricted pair") }
            _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        }
    }

    func testLegacyManagedHubPreserves73DirectionsAndInverseSelection() async throws {
        let authority = makeAuthority()
        let hub = makeEndpoint()
        let peers = (1 ... 72).map { makeEndpoint(windowID: $0 + 1) }
        for peer in peers {
            let grant = try await activateLink(authority, observer: hub, target: peer)
            XCTAssertEqual(grant.capabilities, [.poll, .wait, .read, .sendWhenIdle, .manage])
            let inverse = try await authority.authorizeRequestAttention(requesterEndpoint: peer, liveEndpoints: [peer, hub]).get()
            XCTAssertEqual(inverse.reference.linkID, grant.id)
            let read = await authority.authorize(operation: .monitorRead, observerEndpoint: peer, targetSessionID: hub.sessionID)
            XCTAssertEqual(read, .failure(.noActiveLink))
        }
        try await activateLink(authority, observer: peers[0], target: hub)
        let snapshot = await authority.projectionInputs(forEndpoint: hub)
        XCTAssertEqual(snapshot.inbound.items.map(\.observerSessionID), [peers[0].sessionID])
        XCTAssertEqual(Set(snapshot.outbound.items.map(\.targetSessionID)), Set(peers.map(\.sessionID)))
    }

    @discardableResult
    private func edit(
        _ authority: DomainAgentSessionLinkAuthority,
        _ a: DomainAgentSessionLinkEndpointIdentity, _ b: DomainAgentSessionLinkEndpointIdentity,
        _ choice: DomainAgentSessionLinkPairEdit
    ) async throws -> DomainAgentSessionLinkPairCommit {
        let captured = await authority.pairState(between: a, and: b)
        let pending = try await authority.reservePairEdit(expected: XCTUnwrap(captured), edit: choice)
        var seeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
        for addition in pending.additions where addition.level != .messages {
            seeds[addition.linkID] = .init(
                endpoint: addition.target, snapshot: makeSnapshot(sessionID: addition.target.sessionID), sourcePublicationSequence: 1
            )
        }
        return try await authority.commitPairEdit(pending, seeds: seeds)
    }

    func testPairEditValidatesAllSeedsAndStopWinsOverSuspendedOppositeEdit() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint()
        let b = makeEndpoint()
        await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let original = try await edit(authority, a, b, .confirm(first: .manage, second: .messages))
        let grant = try XCTUnwrap(original.activations.first?.grant)
        let invalid = try await authority.reservePairEdit(expected: original.state, edit: .confirm(first: .observe, second: .manage))
        XCTAssertEqual(invalid.additions.count, 2)
        do {
            _ = try await authority.commitPairEdit(invalid, seeds: [
                invalid.additions[0].linkID: .init(endpoint: b, snapshot: makeSnapshot(sessionID: b.sessionID), sourcePublicationSequence: 2)
            ])
            XCTFail("Partial seed set applied")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .invalidSeed) }
        let unchanged = await authority.pairState(between: a, and: b)
        XCTAssertEqual(unchanged, original.state)
        let pending = try await authority.reservePairEdit(expected: original.state, edit: .confirm(first: .manage, second: .observe))
        XCTAssertEqual(pending.additions.count, 1)
        let seed = try XCTUnwrap(pending.additions.first)
        let bypass = await authority.activateLink(reservation: seed, initialSnapshot: makeSnapshot(sessionID: a.sessionID), sourcePublicationSequence: 1)
        XCTAssertEqual(bypass, .rejected(.unknownReservation))
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        do {
            _ = try await authority.commitPairEdit(pending, seeds: [
                seed.linkID: .init(endpoint: a, snapshot: makeSnapshot(sessionID: a.sessionID), sourcePublicationSequence: 1)
            ])
            XCTFail("Edit crossed Stop")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .stale) }
        let diagnostic = await authority.snapshot()
        XCTAssertEqual(diagnostic.activeLinkCount, 0)
        XCTAssertEqual(diagnostic.pendingReservationCount, 0)
        let page = await authority.communicationPage(for: a)
        XCTAssertEqual(page?.communicationRevision, 2)
        XCTAssertEqual(page?.eligiblePeerCount, 0)
    }

    func testOppositeEditKeepsCursorAndProofButDemotionWithdrawsExactGeneration() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint()
        let b = makeEndpoint()
        await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let original = try await edit(authority, a, b, .confirm(first: .manage, second: .messages))
        let lease = try await authority.authorize(operation: .monitorRead, observerEndpoint: a, targetSessionID: b.sessionID).get()
        let cursor = try await authority.openReadCursor(
            lease: lease, anchor: .init(itemID: "anchor", sequenceIndex: 1, sourceItemsRevision: 1), direction: .tail
        ).get()
        let captured = await authority.communicationProof(sender: a, destinationSessionID: b.sessionID)
        let proof = try XCTUnwrap(captured)
        XCTAssertEqual(proof.reference, lease.reference)
        let reassert = try await edit(authority, a, b, .confirm(first: .manage, second: .messages))
        XCTAssertEqual(original.state, reassert.state)
        let reverse = try await edit(authority, a, b, .confirm(first: .manage, second: .observe))
        XCTAssertEqual(reverse.activations.count, 1)
        let inverse = await authority.communicationProof(sender: a, destinationSessionID: b.sessionID)
        XCTAssertEqual(inverse?.reference, reverse.activations.first?.grant.reference)
        XCTAssertTrue(try proof.withLiveProof { true })
        guard case .resolved = await authority.resolveReadCursor(lease: lease, opaqueCursor: cursor.handle) else {
            return XCTFail("Opposite addition invalidated this direction")
        }
        let before = await authority.projectionInputs(forEndpoint: a)
        XCTAssertEqual(before.communication?.communicationRevision, 2)
        XCTAssertEqual(before.outbound.linkSetRevision, 1)
        let reduced = try await edit(authority, a, b, .confirm(first: .observe, second: .observe))
        XCTAssertEqual(reduced.revocations.map(\.linkID), [lease.linkID])
        XCTAssertThrowsError(try proof.withLiveProof { true })
        XCTAssertTrue(try XCTUnwrap(inverse).withLiveProof { true })
        let stale = await authority.validate(lease: lease)
        XCTAssertEqual(stale, .linkRevoked)
        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.readCursorCount, 0)
        let after = await authority.projectionInputs(forEndpoint: a)
        XCTAssertEqual(after.communication?.communicationRevision, 3)
        XCTAssertEqual(after.outbound.linkSetRevision, 2)
        XCTAssertEqual(after.inbound.linkSetRevision, 1)
    }

    func testScopedProofExpiresWithoutHidingIndependentMessagesAfterRefresh() async throws {
        let clock = LinkTestClock(Date(timeIntervalSince1970: 1000))
        let authority = makeAuthority(now: { clock.now })
        let a = makeEndpoint()
        let b = makeEndpoint()
        await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let neutral = try await edit(authority, a, b, .confirm(first: .messages, second: .messages))
        let deadline = clock.now.addingTimeInterval(100)
        var scopes = DomainDelegationScopeAuthority()
        let scope = try scopes.grant(.init(
            granteeSessionID: a.sessionID, kind: .session(targetSessionID: b.sessionID),
            capabilities: [.observe, .control, .restructure], guardrails: .init(expiresAt: deadline)
        ), scopeID: UUID(), now: clock.now).get()
        let consent = DomainDelegationScopeLinkConsent()
        consent.replace([scope.grant])
        _ = await authority.installScopeConsent(consent)
        let scoped = try await activateLink(authority, observer: a, target: b, sourceScopeID: scope.id)
        let backward = await authority.communicationProof(sender: b, destinationSessionID: a.sessionID)
        let forward = await authority.communicationProof(sender: a, destinationSessionID: b.sessionID)
        XCTAssertEqual(backward?.reference, scoped.reference)
        XCTAssertEqual(forward?.reference, neutral.state.grants.values.first?.reference)
        let blocked = await authority.hasOtherRelationship(forSessionID: b.sessionID, excluding: scoped.reference)
        XCTAssertTrue(blocked)
        do {
            try await edit(authority, a, b, .confirm(first: .observe, second: .messages))
            XCTFail("Edited scope-owned grant")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .scopeOwned) }
        clock.now = deadline
        let stale = await authority.communicationPage(for: a, limit: 0)
        XCTAssertNil(stale)
        let old = try XCTUnwrap(backward)
        XCTAssertThrowsError(try old.withLiveProof { true })
        let changed = await authority.refreshCommunicationConsent()
        XCTAssertEqual(changed, [a, b])
        let current = await authority.communicationPage(for: a)
        XCTAssertEqual(current?.items.first?.yourLevel, .messages)
        XCTAssertEqual(current?.communicationRevision, 3)
        XCTAssertTrue(try XCTUnwrap(forward).withLiveProof { true })
        _ = await authority.revokeLinks(sourceScopeIDs: [scope.id])
        let cleaned = await authority.communicationPage(for: a)
        XCTAssertEqual(cleaned, current)
    }

    func testLegacyCoexistenceAndExplicitNeutralEvidenceNeverBecomeObservation() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint()
        let b = makeEndpoint()
        await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let managed = try await activateLink(authority, observer: a, target: b)
        let both = try await edit(authority, b, a, .restore(level: .messages))
        XCTAssertEqual(both.state.grants.count, 2)
        let page = await authority.communicationPage(for: b)
        XCTAssertEqual(page?.eligiblePeerCount, 1)
        XCTAssertEqual(page?.communicationRevision, 2)
        _ = await authority.revoke(linkID: managed.id, generation: managed.generation, reason: .userRequested)
        let neutral = await authority.communicationProof(sender: a, destinationSessionID: b.sessionID)
        XCTAssertEqual(neutral?.direction, .pair)
        let elevation = DomainAgentSessionLinkCapabilityElevation()
        await authority.installCapabilityElevation(elevation)
        elevation.elevate(observer: a.sessionID)
        let denied = await authority.authorize(operation: .monitorRespond, observerEndpoint: a, targetSessionID: b.sessionID)
        XCTAssertEqual(denied, .failure(.noActiveLink))
        let items = await authority.linkItems(forObservers: [a.sessionID, b.sessionID])
        XCTAssertTrue(items.isEmpty)
        let edges = DomainAgentSessionInventoryEdge.merge(liveItems: items, persistedKeys: [.messages(both.state.key)])
        XCTAssertTrue(edges.isEmpty)
        let upgraded = try await edit(authority, a, b, .confirm(first: .observe, second: .messages))
        XCTAssertEqual(upgraded.revocations.map(\.isMessagesPair), [true])
        let lease = try await authority.authorize(operation: .monitorRespond, observerEndpoint: a, targetSessionID: b.sessionID).get()
        let disclosure = await authority.commitAuthorization(for: lease)
        let elevated = await authority.communicationPage(for: a)
        XCTAssertEqual(elevated?.items.first?.yourLevel, .observe)
        elevation.revokeAll()
        elevation.elevate(observer: a.sessionID)
        let old = try XCTUnwrap(disclosure)
        XCTAssertThrowsError(try old.withAuthorization { true })
        let unchanged = await authority.communicationPage(for: a)
        XCTAssertEqual(unchanged, elevated)
        let reduced = try await edit(authority, a, b, .confirm(first: .messages, second: .messages))
        XCTAssertEqual(reduced.state.grants.values.first?.level, .messages)
        let unlinked = try await edit(authority, b, a, .unlink)
        XCTAssertTrue(unlinked.state.grants.isEmpty)
    }

    func testReadinessRecoveryOvertakingLossRetiresProofAndPendingEdit() async throws {
        let authority = makeAuthority()
        let hub = makeEndpoint()
        let a = makeEndpoint(windowID: 2)
        let b = makeEndpoint(windowID: 3)
        await authority.updateCommunicationEligibility([hub.sessionID: hub, a.sessionID: a, b.sessionID: b])
        try await edit(authority, hub, a, .confirm(first: .messages, second: .messages))
        try await edit(authority, hub, b, .confirm(first: .messages, second: .messages))
        let issued = await authority.communicationProof(sender: hub, destinationSessionID: a.sessionID)
        let unaffected = await authority.communicationProof(sender: hub, destinationSessionID: b.sessionID)
        let proof = try XCTUnwrap(issued)
        let capture = await authority.pairState(between: hub, and: a)
        let pending = try await authority.reservePairEdit(expected: XCTUnwrap(capture), edit: .unlink)
        let loss = authority.communicationReadiness.sample([a.sessionID: nil])
        let recovery = authority.communicationReadiness.sample([a.sessionID: a])
        let repeated = authority.communicationReadiness.sample([a.sessionID: a])
        XCTAssertThrowsError(try proof.withLiveProof { true })
        XCTAssertEqual(try unaffected?.withLiveProof { true }, true)
        let staleCount = await authority.communicationPage(for: hub, limit: 0)
        XCTAssertNil(staleCount, "Even an omitted peer affects counts")
        let other = await authority.communicationPage(for: b)
        XCTAssertEqual(other?.eligiblePeerCount, 1)
        await authority.applyCommunicationReadiness(recovery)
        await authority.applyCommunicationReadiness(loss)
        do {
            _ = try await authority.commitPairEdit(pending)
            XCTFail("A reserved edit cannot cross a withdrawn endpoint epoch")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .stale) }
        XCTAssertThrowsError(try proof.withLiveProof { true })
        let fresh = await authority.communicationProof(sender: hub, destinationSessionID: a.sessionID)
        XCTAssertEqual(try fresh?.withLiveProof { true }, true)
        XCTAssertEqual(fresh?.reference, proof.reference)
        let unchanged = await authority.applyCommunicationReadiness(repeated)
        XCTAssertTrue(unchanged.isEmpty)
        XCTAssertEqual(try fresh?.withLiveProof { true }, true)
    }

    func testCommunicationReadsStayBoundedWithTenThousandPendingLossesAndHiddenWithdrawals() async throws {
        let authority = makeAuthority()
        let readiness = authority.communicationReadiness
        let hub = makeEndpoint()
        let peers = (2 ... 4).map { makeEndpoint(windowID: $0) }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        let first = peers[0], hidden = peers[1], late = peers[2]
        await authority.updateCommunicationEligibility([
            hub.sessionID: hub, first.sessionID: first, hidden.sessionID: hidden, late.sessionID: late
        ])
        try await activateLink(authority, observer: hub, target: first)
        try await activateLink(authority, observer: hub, target: hidden)
        _ = readiness.sample(Dictionary(uniqueKeysWithValues: (0 ..< 10000).map { _ in (UUID(), nil) }))
        #if DEBUG
            let baseline = readiness.test_inventoryVisits
        #endif
        let count = await authority.communicationPage(for: hub, limit: 0)
        let prefix = await authority.communicationPage(for: hub, limit: 1)
        let proof = await authority.communicationProof(sender: hub, destinationSessionID: first.sessionID)
        XCTAssertEqual(count?.eligiblePeerCount, 2)
        XCTAssertEqual(count?.items, [])
        XCTAssertEqual(prefix?.items.map(\.endpoint), [first])
        XCTAssertNotNil(proof)
        #if DEBUG
            // One readiness lookup per page, including both count-only checks for proof selection.
            XCTAssertEqual(readiness.test_inventoryVisits - baseline, 4)
        #endif

        let loss = readiness.sample([hidden.sessionID: nil])
        let repeated = readiness.sample([hidden.sessionID: nil])
        let stalePrefix = await authority.communicationPage(for: hub, limit: 1)
        let staleCount = await authority.communicationPage(for: hub, limit: 0)
        XCTAssertNil(stalePrefix)
        XCTAssertNil(staleCount)
        XCTAssertEqual(try proof?.withLiveProof { true }, true, "The veto affects counts, not an unrelated pair's proof")

        // A new edge to an already withdrawn endpoint inherits its veto. Acknowledging
        // the first loss must neither clear that veto nor leave a duplicate behind.
        let lateLoss = readiness.sample([late.sessionID: nil])
        let grant = try await activateLink(authority, observer: hub, target: late)
        await authority.applyCommunicationReadiness(loss)
        await authority.applyCommunicationReadiness(repeated)
        let stillStale = await authority.communicationPage(for: hub, limit: 0)
        XCTAssertNil(stillStale)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let reduced = await authority.communicationPage(for: hub)
        XCTAssertEqual(reduced?.items.map(\.endpoint), [first])
        XCTAssertEqual(reduced?.eligiblePeerCount, 1)
        await authority.applyCommunicationReadiness(lateLoss)
        let settled = await authority.communicationPage(for: hub)
        XCTAssertEqual(settled, reduced)
    }

    func testIndexedHubVisibilityHiddenChangesExactIdentityAndBulkRemoval() async throws {
        let authority = makeAuthority()
        let hub = makeEndpoint()
        let peers = (1 ... 15).map { makeEndpoint(windowID: $0 + 1) }.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        await authority.updateCommunicationEligibility([hub.sessionID: hub])
        for peer in peers {
            await authority.updateCommunicationEligibility([peer.sessionID: peer])
            try await edit(authority, hub, peer, .confirm(first: .messages, second: .messages))
        }
        let initial = await authority.communicationPage(for: hub)
        XCTAssertEqual(initial?.items.map(\.endpoint), Array(peers.prefix(12)))
        XCTAssertEqual(initial?.eligiblePeerCount, 15)
        let tail = await authority.communicationPage(for: hub, offset: 12)
        XCTAssertEqual(tail?.items.map(\.endpoint), Array(peers.suffix(3)))
        try await edit(authority, hub, peers[13], .confirm(first: .messages, second: .manage))
        let later = await authority.communicationPage(for: hub)
        XCTAssertEqual(later?.items, initial?.items)
        XCTAssertEqual(later?.communicationRevision, 16)
        let old = await authority.communicationProof(sender: hub, destinationSessionID: peers[2].sessionID)
        let capture = await authority.pairState(between: hub, and: peers[2])
        let beforeLoss = try XCTUnwrap(capture)
        let touched = await authority.updateCommunicationEligibility([peers[13].sessionID: nil, peers[2].sessionID: nil])
        XCTAssertEqual(touched, [hub, peers[13], peers[2]])
        let hidden = await authority.communicationPage(for: hub)
        XCTAssertEqual(hidden?.eligiblePeerCount, 13)
        XCTAssertEqual(hidden?.communicationRevision, 17)
        XCTAssertEqual(hidden?.items.last?.endpoint, peers[12])
        await authority.updateCommunicationEligibility([peers[2].sessionID: peers[2]])
        let original = try XCTUnwrap(old)
        XCTAssertThrowsError(try original.withLiveProof { true })
        do {
            _ = try await authority.reservePairEdit(expected: beforeLoss, edit: .confirm(first: .manage, second: .manage))
            XCTFail("Pre-loss capture crossed eligibility restoration")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .stale) }
        for (sender, id) in [(peers[0], peers[1].sessionID), (hub, hub.sessionID), (hub, UUID()), (makeEndpoint(sessionID: hub.sessionID), peers[0].sessionID)] {
            let denied = await authority.communicationProof(sender: sender, destinationSessionID: id)
            XCTAssertNil(denied)
        }
        let notices = await authority.invalidateSession(sessionID: hub.sessionID, reason: .sessionDeleted)
        XCTAssertEqual(notices.count, 15)
        for peer in peers where peer != peers[13] {
            let ended = await authority.communicationPage(for: peer)
            XCTAssertEqual(ended?.eligiblePeerCount, 0)
            XCTAssertEqual(ended?.communicationRevision, peer == peers[2] ? 4 : 2)
        }
    }

    func testCommunicationRequiresUniqueUserOwnedCurrentBindingAtBothEnds() {
        let workspaceID = UUID()
        let binding = AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID(), workspaceID: workspaceID)
        func candidate(
            window: Int = 1, child: Bool = false, controlled: Bool = false, external: Bool = false,
            role: Bool = true, deleting: Bool = false, transition: UInt64 = 1
        ) -> AgentSessionLinkEndpointCandidate {
            .init(
                windowID: window, workspaceID: workspaceID, tabID: binding.tabID, sessionID: binding.sessionID,
                persistentBindingGeneration: binding.generation, bindingTransitionGeneration: transition,
                isTopLevel: !child, hasLoadedPersistedState: true, bindingTransitionInProgress: false,
                isClosing: false, isMCPControlled: controlled, isMCPOriginated: external, roleAllowsOutboundMonitoring: role,
                displayName: nil, providerDisplayName: nil, locationLabel: nil,
                restorationReadiness: .authoritative(.init(bindingIdentity: binding, bindingTransitionGeneration: 1), .persistedPayloadApplied),
                isDeletionInProgress: deleting
            )
        }
        func resolve(_ candidates: [AgentSessionLinkEndpointCandidate], tool: Bool = true, computerUse: Bool = false) -> DomainAgentSessionLinkEndpointIdentity? {
            AgentSessionLinkEndpointResolver.communicationEndpoint(
                sessionID: binding.sessionID, candidates: candidates, toolEnabled: tool, computerUseActive: computerUse
            )
        }
        let valid = candidate()
        XCTAssertEqual(resolve([valid]), valid.domainEndpoint)
        XCTAssertNil(resolve([valid, candidate(window: 2)]))
        XCTAssertNil(resolve([valid], tool: false))
        XCTAssertNil(resolve([valid], computerUse: true))
        for invalid in [
            candidate(child: true),
            candidate(controlled: true),
            candidate(external: true),
            candidate(role: false),
            candidate(deleting: true),
            candidate(transition: 2)
        ] {
            XCTAssertNil(resolve([invalid]))
        }
    }

    func testPreseededReductionPreemptsOppositeAdditionAndLaneReservationRechecksQualification() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint()
        let b = makeEndpoint()
        let lane = makeEndpoint()
        await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])
        let initial = try await edit(authority, a, b, .confirm(first: .manage, second: .messages))
        let pending = try await authority.reservePairEdit(expected: initial.state, edit: .confirm(first: .manage, second: .manage))
        guard case let .reserved(creation, _) = await authority.reserveLink(observer: b, target: lane, requiresExistingDirectLink: true) else {
            return XCTFail("Managed inbound did not qualify")
        }
        let reduced = try await authority.applyPairEdit(
            expected: initial.state, edit: .confirm(first: .observe, second: .messages),
            seedsByTarget: [b: .init(endpoint: b, snapshot: makeSnapshot(sessionID: b.sessionID), sourcePublicationSequence: 2)]
        )
        XCTAssertEqual(reduced.state.grants.values.first?.level, .observe)
        let activation = await authority.activateLink(
            reservation: creation, initialSnapshot: makeSnapshot(sessionID: lane.sessionID), sourcePublicationSequence: 1
        )
        XCTAssertEqual(activation, .rejected(.observerHasNoActiveLink))
        do {
            _ = try await authority.commitPairEdit(pending)
            XCTFail("Stale addition after demotion")
        } catch { XCTAssertEqual(error as? DomainAgentSessionLinkPairError, .stale) }
        for observer in [a, b] {
            let attempt = await authority.reserveLink(observer: observer, target: lane, requiresExistingDirectLink: true)
            XCTAssertEqual(attempt, .rejected(.observerHasNoActiveLink))
        }
    }

    // MARK: - Fixtures

    private func makeAuthority(
        lifecycleGeneration: UInt64 = 1,
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1000) }
    ) -> DomainAgentSessionLinkAuthority {
        DomainAgentSessionLinkAuthority(
            identity: DomainRuntimeIdentity(
                runtimeID: UUID(),
                lifecycleGeneration: lifecycleGeneration,
                processID: 1,
                mode: .app,
                createdAt: Date(timeIntervalSince1970: 0)
            ),
            now: now
        )
    }

    private func makeEndpoint(
        windowID: Int = 1,
        workspaceID: UUID = UUID(),
        tabID: UUID = UUID(),
        sessionID: UUID = UUID(),
        persistentBindingGeneration: UUID? = UUID(),
        bindingTransitionGeneration: UInt64 = 1
    ) -> DomainAgentSessionLinkEndpointIdentity {
        DomainAgentSessionLinkEndpointIdentity(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: sessionID,
            persistentBindingGeneration: persistentBindingGeneration,
            bindingTransitionGeneration: bindingTransitionGeneration
        )
    }

    private func makeSnapshot(
        sessionID: UUID,
        status: DomainAgentSessionLinkStatus = .idle,
        pendingInteractionKind: DomainAgentSessionLinkPendingInteractionKind? = nil,
        displayName: String? = "Target",
        visibleRowCount: Int = 3,
        board: DomainAgentSessionLaneBoard = .empty,
        // `nil` derives the ordinary case. Pass `false` for the state that motivates `until: sendable`:
        // status-idle with no interaction, but still committing, queued, or preparing.
        idleForSend: Bool? = nil
    ) -> DomainAgentSessionObservationSnapshot {
        DomainAgentSessionObservationSnapshot(
            sessionID: sessionID,
            displayName: displayName,
            providerDisplayName: "Codex CLI",
            status: status,
            board: board,
            idleForSend: idleForSend ?? (status == .idle && pendingInteractionKind == nil),
            pendingInteractionKind: pendingInteractionKind,
            latestVisibleAssistantPreview: "preview",
            visibleRowCount: visibleRowCount,
            lastActivityAt: Date(timeIntervalSince1970: 500)
        )
    }

    @discardableResult
    private func activateLink(
        _ authority: DomainAgentSessionLinkAuthority,
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity,
        sourcePublicationSequence: UInt64 = 1,
        status: DomainAgentSessionLinkStatus = .idle,
        capabilities: Set<DomainAgentSessionLinkCapability> = DomainAgentSessionLinkCapability.managed,
        sourceScopeID: UUID? = nil
    ) async throws -> DomainAgentSessionLinkGrant {
        let reservation = await authority.reserveLink(
            observer: observer, target: target, capabilities: capabilities, sourceScopeID: sourceScopeID
        )
        guard case let .reserved(pending, _) = reservation else {
            XCTFail("Expected reservation, got \(reservation)")
            throw FixtureError.reservationFailed
        }
        let activation = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID, status: status),
            sourcePublicationSequence: sourcePublicationSequence
        )
        guard case let .activated(activated) = activation else {
            XCTFail("Expected activation, got \(activation)")
            throw FixtureError.activationFailed
        }
        return activated.grant
    }

    func testOutboundWakeRoleSampleCannotSurviveRevocationOrBorrowAnotherWindow() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let twin = makeEndpoint(windowID: observer.windowID + 1, sessionID: observer.sessionID)
        let target = makeEndpoint()
        let grant = try await activateLink(authority, observer: observer, target: target)
        let sampled = await authority.outboundGrantCommit(observerEndpoint: observer)
        let foreign = await authority.outboundGrantCommit(observerEndpoint: twin)
        let inbound = await authority.outboundGrantCommit(observerEndpoint: target)
        XCTAssertEqual(sampled.withLiveGrant { true }, true)
        XCTAssertNil(foreign.withLiveGrant { true })
        XCTAssertNil(inbound.withLiveGrant { true })
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        _ = try await activateLink(authority, observer: observer, target: target)
        XCTAssertNil(sampled.withLiveGrant { XCTFail("The revoked grant must not enter the mutation") })
        let fresh = await authority.outboundGrantCommit(observerEndpoint: observer)
        XCTAssertEqual(fresh.withLiveGrant { true }, true)
    }

    func testOverseerMessageWithdrawalTracksOnlyTheIssuingRecord() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let source = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: source, capabilities: [])
        let ref = DomainAgentSessionLinkReference(linkID: grant.id, generation: grant.generation)
        let issued = await authority.overseerMessageWithdrawal(observer: observer, reference: ref, source: source)
        let check = try XCTUnwrap(issued)
        let rebound = makeEndpoint(windowID: 2, sessionID: source.sessionID)
        let otherObserver = makeEndpoint(sessionID: observer.sessionID)
        let stale = DomainAgentSessionLinkReference(linkID: grant.id, generation: grant.generation + 1)
        for (owner, reference, target) in [(observer, ref, rebound), (otherObserver, ref, source), (observer, stale, source)] {
            let mismatch = await authority.overseerMessageWithdrawal(observer: owner, reference: reference, source: target)
            XCTAssertNil(mismatch)
            XCTAssertFalse(check.messageStillLive(reference: reference, observer: owner, source: target))
        }
        let sibling = try await activateLink(authority, observer: observer, target: makeEndpoint(windowID: 3))
        _ = await authority.revoke(linkID: sibling.id, generation: sibling.generation, reason: .userRequested)
        XCTAssertTrue(check.messageStillLive(reference: ref, observer: observer, source: source))
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let next = try await activateLink(authority, observer: observer, target: source, capabilities: [.poll])
        let newRef = DomainAgentSessionLinkReference(linkID: next.id, generation: next.generation)
        let reissued = await authority.overseerMessageWithdrawal(observer: observer, reference: newRef, source: source)
        let fresh = try XCTUnwrap(reissued)
        XCTAssertFalse(check.messageStillLive(reference: ref, observer: observer, source: source))
        XCTAssertFalse(fresh.messageStillLive(reference: ref, observer: observer, source: source))
        await authority.beginDrain()
        let draining = await authority.overseerMessageWithdrawal(observer: observer, reference: newRef, source: source)
        XCTAssertNil(draining)
        XCTAssertTrue(fresh.messageStillLive(reference: newRef, observer: observer, source: source))
        await authority.finishShutdown()
        XCTAssertFalse(fresh.messageStillLive(reference: newRef, observer: observer, source: source))
    }

    func testOverseerMessageWithdrawalChecksLiveConsentBeforeLinkCleanup() async throws {
        for expires in [false, true] {
            let clock = LinkTestClock(Date(timeIntervalSince1970: 1000))
            let authority = makeAuthority(now: { clock.now })
            let observer = makeEndpoint()
            let source = makeEndpoint(windowID: 2)
            let deadline = Date(timeIntervalSince1970: 1100)
            var scopes = DomainDelegationScopeAuthority()
            let scope = try scopes.grant(.init(
                granteeSessionID: observer.sessionID, kind: .session(targetSessionID: source.sessionID),
                capabilities: [.observe, .control, .restructure], guardrails: .init(expiresAt: deadline)
            ), scopeID: UUID(), now: clock.now).get()
            let consent = DomainDelegationScopeLinkConsent()
            consent.replace([scope.grant])
            let installed = await authority.installScopeConsent(consent)
            XCTAssertTrue(installed)
            let grant = try await activateLink(authority, observer: observer, target: source, sourceScopeID: scope.id)
            let ref = DomainAgentSessionLinkReference(linkID: grant.id, generation: grant.generation)
            let issued = await authority.overseerMessageWithdrawal(observer: observer, reference: ref, source: source)
            let check = try XCTUnwrap(issued)
            XCTAssertTrue(check.messageStillLive(reference: ref, observer: observer, source: source))
            if expires {
                clock.now = deadline
            } else {
                consent.replace([])
            }
            XCTAssertFalse(check.messageStillLive(reference: ref, observer: observer, source: source))
            let denied = await authority.overseerMessageWithdrawal(observer: observer, reference: ref, source: source)
            XCTAssertNil(denied)
            let count = await authority.snapshot().activeLinkCount
            XCTAssertEqual(count, 1)
        }
    }

    func testCommitAuthorizationRejectsRevocationAfterAsyncValidationAndRelink() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint()
        let grant = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorWorktreeBinding, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let issued = await authority.commitAuthorization(for: lease)
        let authorization = try XCTUnwrap(issued)
        // Model the MainActor continuation parked after a successful asynchronous validation.
        let validation = await authority.validate(lease: lease)
        XCTAssertNil(validation)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        _ = try await activateLink(authority, observer: observer, target: target)
        var published = false
        XCTAssertThrowsError(try authorization.withAuthorization { published = true }) { error in
            XCTAssertEqual(error as? DomainAgentSessionLinkError, .linkRevoked)
        }
        XCTAssertFalse(published, "A previously validated lease cannot publish behind revocation or adopt a replacement grant")
        let successor = try await authority.authorize(
            operation: .monitorWorktreeBinding, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let successorIssued = await authority.commitAuthorization(for: successor)
        try XCTUnwrap(successorIssued).withAuthorization { published = true }
        XCTAssertTrue(published, "The replacement grant remains usable by a fresh operation")
    }

    func testCommitAuthorizationDoesNotCacheCapabilityElevation() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint()
        let elevation = DomainAgentSessionLinkCapabilityElevation()
        await authority.installCapabilityElevation(elevation)
        elevation.elevate(observer: observer.sessionID)
        _ = try await activateLink(authority, observer: observer, target: target, capabilities: [.poll])
        let lease = try await authority.authorize(
            operation: .monitorWorktreeBinding, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let issued = await authority.commitAuthorization(for: lease)
        let authorization = try XCTUnwrap(issued)
        elevation.revokeAll()
        var published = false
        XCTAssertThrowsError(try authorization.withAuthorization { published = true }) { error in
            XCTAssertEqual(error as? DomainAgentSessionLinkError, .capabilityDenied)
        }
        XCTAssertFalse(published)
    }

    func testElevatedObserveLinkDoesNotSuppressQuestionPresentation() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint()
        let elevation = DomainAgentSessionLinkCapabilityElevation()
        await authority.installCapabilityElevation(elevation)
        elevation.elevate(observer: observer.sessionID)
        _ = try await activateLink(authority, observer: observer, target: target, capabilities: [.poll])
        _ = try await authority.authorize(
            operation: .monitorRespond, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let proofs = await authority.inboundManagePresentationProofs(targetEndpoint: target)
        XCTAssertTrue(proofs.isEmpty)
    }

    func testCommitAuthorizationIsInvalidatedByRuntimeShutdown() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint()
        _ = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorWorktreeBinding, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let issued = await authority.commitAuthorization(for: lease)
        let authorization = try XCTUnwrap(issued)
        await authority.finishShutdown()
        var published = false
        XCTAssertThrowsError(try authorization.withAuthorization { published = true })
        XCTAssertFalse(published)
    }

    private func pollState(
        _ authority: DomainAgentSessionLinkAuthority,
        observer: DomainAgentSessionLinkEndpointIdentity,
        target: DomainAgentSessionLinkEndpointIdentity
    ) async throws -> DomainAgentSessionLinkTargetState {
        let lease = try await authority.authorize(
            operation: .monitorPoll, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let state = await authority.targetState(for: lease)
        return try XCTUnwrap(state)
    }

    private func waitUntilParked(
        _ authority: DomainAgentSessionLinkAuthority,
        count: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        for _ in 0 ..< 400 {
            if await authority.snapshot().parkedWaiterCount >= count {
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Waiter never parked", file: file, line: line)
    }

    func testExactMembershipTracksPartialRevocationReplacementAndShutdown() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let first = makeEndpoint()
        let second = makeEndpoint()
        let firstGrant = try await activateLink(authority, observer: observer, target: first)
        _ = try await activateLink(authority, observer: observer, target: second)
        let outbound = await authority.hasActiveOutboundLink(observerEndpoint: observer)
        let inboundOnly = await authority.hasActiveLink(endpoint: first)
        let notOutbound = await authority.hasActiveOutboundLink(observerEndpoint: first)
        XCTAssertTrue(outbound)
        XCTAssertTrue(inboundOnly)
        XCTAssertFalse(notOutbound)
        _ = await authority.revoke(linkID: firstGrant.id, generation: firstGrant.generation, reason: .userRequested)
        let stillOutbound = await authority.hasActiveOutboundLink(observerEndpoint: observer)
        let removed = await authority.hasActiveLink(endpoint: first)
        XCTAssertTrue(stillOutbound, "Removing one of multiple links must retain the remaining membership")
        XCTAssertFalse(removed)
        let replacement = makeEndpoint(sessionID: second.sessionID)
        _ = try await activateLink(authority, observer: first, target: replacement)
        let oldTarget = await authority.hasActiveLink(endpoint: second)
        let oldObserver = await authority.hasActiveOutboundLink(observerEndpoint: observer)
        let newTarget = await authority.hasActiveLink(endpoint: replacement)
        XCTAssertFalse(oldTarget)
        XCTAssertFalse(oldObserver, "Replacing the target incarnation revokes its previous observer membership")
        XCTAssertTrue(newTarget)
        await authority.finishShutdown()
        let shutDownObserver = await authority.hasActiveOutboundLink(observerEndpoint: first)
        let shutDownTarget = await authority.hasActiveLink(endpoint: replacement)
        XCTAssertFalse(shutDownObserver)
        XCTAssertFalse(shutDownTarget)
    }

    // MARK: - Reservation, activation, invariants

    func testActivationSeedsInitialSnapshotSoFirstPollIsNeverEmpty() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)

        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let state = await authority.targetState(for: lease)
        XCTAssertEqual(state?.sessionID, target.sessionID)
        XCTAssertEqual(state?.linkID, grant.id)
        XCTAssertEqual(state?.snapshot.displayName, "Target")
        XCTAssertFalse(state?.waitCursor.isEmpty ?? true)
    }

    func testDuplicateEndpointPairReturnsExistingGrantInsteadOfSecondGeneration() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)

        let second = await authority.reserveLink(observer: observer, target: target)
        guard case let .existing(existing) = second else {
            return XCTFail("Expected existing link, got \(second)")
        }
        XCTAssertEqual(existing.id, grant.id)
        XCTAssertEqual(existing.generation, grant.generation)
        let inventory = await authority.links(forObserver: observer.sessionID)
        XCTAssertEqual(inventory.items.count, 1)
    }

    func testActiveGrantLookupIsGenerationQualifiedReadOnlyAndEndsAtRevocation() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)
        let reference = DomainAgentSessionLinkReference(
            linkID: grant.id,
            generation: grant.generation
        )
        let revisionBeforeLookup = await authority.snapshot().authorityRevision

        let active = await authority.activeGrant(for: reference)
        let staleGeneration = await authority.activeGrant(for: DomainAgentSessionLinkReference(
            linkID: grant.id,
            generation: grant.generation &+ 1
        ))
        let unknownLink = await authority.activeGrant(for: DomainAgentSessionLinkReference(
            linkID: UUID(),
            generation: grant.generation
        ))
        let revisionAfterLookup = await authority.snapshot().authorityRevision

        XCTAssertEqual(active, grant)
        XCTAssertNil(staleGeneration)
        XCTAssertNil(unknownLink)
        XCTAssertEqual(revisionAfterLookup, revisionBeforeLookup)

        _ = await authority.revoke(
            linkID: grant.id,
            generation: grant.generation,
            reason: .userRequested
        )
        let afterRevocation = await authority.activeGrant(for: reference)
        XCTAssertNil(afterRevocation)
    }

    func testSelfMonitorAndUnresolvedBindingsAreRejected() async {
        let authority = makeAuthority()
        let sessionID = UUID()
        let selfEndpoint = makeEndpoint(sessionID: sessionID)
        let selfReservation = await authority.reserveLink(observer: selfEndpoint, target: selfEndpoint)
        XCTAssertEqual(selfReservation, .rejected(.selfMonitor))

        let unboundObserver = makeEndpoint(persistentBindingGeneration: nil)
        let target = makeEndpoint(windowID: 2)
        let observerRejection = await authority.reserveLink(observer: unboundObserver, target: target)
        XCTAssertEqual(observerRejection, .rejected(.observerBindingUnresolved))

        let unboundTarget = makeEndpoint(windowID: 2, persistentBindingGeneration: nil)
        let targetRejection = await authority.reserveLink(observer: makeEndpoint(), target: unboundTarget)
        XCTAssertEqual(targetRejection, .rejected(.targetBindingUnresolved))
    }

    func testExistingOutboundRequirementIsRecheckedAtomicallyAtActivation() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let existingTarget = makeEndpoint(windowID: 2)
        let newTarget = makeEndpoint(windowID: 3)

        let noAuthority = await authority.reserveLink(
            observer: observer,
            target: newTarget,
            requiresExistingOutboundLink: true
        )
        XCTAssertEqual(noAuthority, .rejected(.observerHasNoActiveOutboundLink))

        let existingGrant = try await activateLink(
            authority,
            observer: observer,
            target: existingTarget
        )
        let conditional = await authority.reserveLink(
            observer: observer,
            target: newTarget,
            requiresExistingOutboundLink: true
        )
        guard case let .reserved(pending, _) = conditional else {
            return XCTFail("expected conditional reservation, got \(conditional)")
        }

        _ = await authority.revoke(
            linkID: existingGrant.id,
            generation: existingGrant.generation,
            reason: .userRequested
        )
        let activation = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: newTarget.sessionID),
            sourcePublicationSequence: 1
        )

        XCTAssertEqual(activation, .rejected(.observerHasNoActiveOutboundLink))
        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
    }

    func testMultipleObserversMayMonitorOneTargetWithoutArtificialCap() async throws {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 9)
        var observers: [DomainAgentSessionLinkEndpointIdentity] = []
        for index in 0 ..< 12 {
            let observer = makeEndpoint(windowID: index)
            observers.append(observer)
            try await activateLink(authority, observer: observer, target: target)
        }
        let inbound = await authority.links(forTarget: target.sessionID)
        XCTAssertEqual(inbound.items.count, 12)
        for observer in observers {
            let outbound = await authority.links(forObserver: observer.sessionID)
            XCTAssertEqual(outbound.items.count, 1)
        }
        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.observedTargetCount, 1)
    }

    func testActivationRollsBackWhenTargetEndpointDrifted() async {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let reservation = await authority.reserveLink(observer: observer, target: target)
        guard case let .reserved(pending, _) = reservation else { return XCTFail("expected reservation") }

        let mismatch = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: UUID()),
            sourcePublicationSequence: 1
        )
        XCTAssertEqual(mismatch, .rejected(.snapshotSessionMismatch))
        let retry = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 1
        )
        XCTAssertEqual(retry, .rejected(.unknownReservation))
        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
        XCTAssertEqual(snapshot.activeLinkCount, 0)
    }

    func testConcurrentReservationsForOneTargetElectExactlyOneFirstInboundInstaller() async {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 9)
        let observerA = makeEndpoint(windowID: 1)
        let observerB = makeEndpoint(windowID: 2)

        // Both reservations are taken before either activates, which is exactly the two-observers-
        // added-back-to-back race. Only one may be told to install the target observation and its
        // serial publication chain.
        let first = await authority.reserveLink(observer: observerA, target: target)
        let second = await authority.reserveLink(observer: observerB, target: target)
        guard case let .reserved(pendingA, _) = first, case let .reserved(pendingB, _) = second else {
            return XCTFail("expected two reservations, got \(first) and \(second)")
        }
        XCTAssertTrue(pendingA.provisionallyInstallsTargetObservation)
        XCTAssertFalse(
            pendingB.provisionallyInstallsTargetObservation,
            "a second concurrent observer must not install a duplicate observation chain"
        )

        let activationA = await authority.activateLink(
            reservation: pendingA,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 11
        )
        XCTAssertTrue(activationA.installsTargetObservation)
        let activationB = await authority.activateLink(
            reservation: pendingB,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 1
        )
        XCTAssertFalse(
            activationB.installsTargetObservation,
            "joining an existing target record never grants the observation role"
        )

        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.activeLinkCount, 2)
        XCTAssertEqual(snapshot.observedTargetCount, 1, "both links share one target record")

        // The joining activation's lower sequence must not have moved the installing chain's fence.
        let stale = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 5
        )
        XCTAssertEqual(
            stale,
            .stale(currentSourcePublicationSequence: 11),
            "high-water must still reflect the installing chain, not the joining activation"
        )
        let accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 12
        )
        guard case .accepted = accepted else { return XCTFail("expected accepted, got \(accepted)") }

        // Once the first inbound link is active, a later reservation is also not the installer.
        let third = await authority.reserveLink(observer: makeEndpoint(windowID: 3), target: target)
        guard case let .reserved(pendingC, _) = third else { return XCTFail("expected reservation") }
        XCTAssertFalse(pendingC.provisionallyInstallsTargetObservation)
    }

    func testInstallerRoleIsReElectedWhenTheElectedReservationIsAbandoned() async {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 9)
        let elected = await authority.reserveLink(observer: makeEndpoint(windowID: 1), target: target)
        let sibling = await authority.reserveLink(observer: makeEndpoint(windowID: 2), target: target)
        guard case let .reserved(pendingElected, _) = elected,
              case let .reserved(pendingSibling, _) = sibling
        else {
            return XCTFail("expected two reservations")
        }
        XCTAssertTrue(pendingElected.provisionallyInstallsTargetObservation)
        XCTAssertFalse(pendingSibling.provisionallyInstallsTargetObservation)

        // The elected reservation never activates: its seed build failed and the bridge rolled back.
        await authority.abandonReservation(pendingElected)

        let activation = await authority.activateLink(
            reservation: pendingSibling,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 7
        )
        guard case .activated = activation else {
            return XCTFail("expected activation, got \(activation)")
        }
        XCTAssertTrue(
            activation.installsTargetObservation,
            "the surviving sibling creates the target record and must inherit the installer role"
        )

        // The surviving activation owns the fence, so its own chain sequence is authoritative.
        let stale = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 7
        )
        XCTAssertEqual(stale, .stale(currentSourcePublicationSequence: 7))
        let accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 8
        )
        guard case .accepted = accepted else { return XCTFail("expected accepted, got \(accepted)") }
        let observedTargets = await authority.snapshot().observedTargetCount
        XCTAssertEqual(observedTargets, 1)
    }

    func testInstallerRoleIsReElectedWhenTheElectedObserverIsInvalidatedBeforeSiblingActivation() async {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 9)
        let electedObserver = makeEndpoint(windowID: 1)
        let elected = await authority.reserveLink(observer: electedObserver, target: target)
        let sibling = await authority.reserveLink(observer: makeEndpoint(windowID: 2), target: target)
        guard case let .reserved(pendingElected, _) = elected,
              case let .reserved(pendingSibling, _) = sibling
        else {
            return XCTFail("expected two reservations")
        }
        XCTAssertTrue(pendingElected.provisionallyInstallsTargetObservation)
        XCTAssertFalse(pendingSibling.provisionallyInstallsTargetObservation)

        // The elected observer's window/tab closes before it activates.
        _ = await authority.invalidate(endpoint: electedObserver, reason: .windowClosed)
        let afterInvalidation = await authority.snapshot()
        XCTAssertEqual(afterInvalidation.pendingReservationCount, 1)

        let staleActivation = await authority.activateLink(
            reservation: pendingElected,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 3
        )
        XCTAssertEqual(staleActivation, .rejected(.unknownReservation))

        let activation = await authority.activateLink(
            reservation: pendingSibling,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 4
        )
        guard case .activated = activation else {
            return XCTFail("expected activation, got \(activation)")
        }
        XCTAssertTrue(
            activation.installsTargetObservation,
            "an invalidated elected reservation must not strand the target without a publisher"
        )
        let accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 5
        )
        guard case .accepted = accepted else { return XCTFail("expected accepted, got \(accepted)") }
    }

    func testLastInboundRevocationReleasesTheInstallerRoleForTheNextActivation() async throws {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 9)
        let observer = makeEndpoint(windowID: 1)
        let grant = try await activateLink(
            authority,
            observer: observer,
            target: target,
            sourcePublicationSequence: 20
        )
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .tabClosed)
        let observedAfterRevocation = await authority.snapshot().observedTargetCount
        XCTAssertEqual(observedAfterRevocation, 0)

        // A fresh observer re-creates the target record and must be told to install again.
        let reservation = await authority.reserveLink(observer: makeEndpoint(windowID: 2), target: target)
        guard case let .reserved(pending, _) = reservation else { return XCTFail("expected reservation") }
        XCTAssertTrue(pending.provisionallyInstallsTargetObservation)
        let activation = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 1
        )
        XCTAssertTrue(activation.installsTargetObservation)
        // The new chain restarts at a low sequence and must not be fenced by the dead chain's mark.
        let accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 2
        )
        guard case .accepted = accepted else { return XCTFail("expected accepted, got \(accepted)") }
    }

    // MARK: - Membership revisions

    func testInboundMembershipRevisionIsTrackedSeparatelyFromOutboundRevision() async throws {
        let authority = makeAuthority()
        let hub = makeEndpoint(windowID: 1)
        let observerB = makeEndpoint(windowID: 2)
        let downstream = makeEndpoint(windowID: 3)

        let firstInbound = try await activateLink(authority, observer: observerB, target: hub)
        var inbound = await authority.links(forTarget: hub.sessionID)
        XCTAssertEqual(inbound.linkSetRevision, 1)
        XCTAssertEqual(inbound.items.count, 1)

        // The hub session is also an observer of a third session. Its outbound revision must not
        // alias, or advance, its inbound revision.
        try await activateLink(authority, observer: hub, target: downstream)
        inbound = await authority.links(forTarget: hub.sessionID)
        let hubOutbound = await authority.links(forObserver: hub.sessionID)
        XCTAssertEqual(inbound.linkSetRevision, 1, "an outbound add must not bump inbound membership")
        XCTAssertEqual(hubOutbound.linkSetRevision, 1)
        XCTAssertEqual(hubOutbound.items.count, 1)

        // A second inbound observer advances only the inbound revision.
        try await activateLink(authority, observer: makeEndpoint(windowID: 4), target: hub)
        inbound = await authority.links(forTarget: hub.sessionID)
        XCTAssertEqual(inbound.linkSetRevision, 2)
        XCTAssertEqual(inbound.items.count, 2)
        let hubOutboundAfter = await authority.links(forObserver: hub.sessionID)
        XCTAssertEqual(hubOutboundAfter.linkSetRevision, 1)

        // Inbound revocation advances it again.
        _ = await authority.revoke(
            linkID: firstInbound.id,
            generation: firstInbound.generation,
            reason: .userRequested
        )
        inbound = await authority.links(forTarget: hub.sessionID)
        XCTAssertEqual(inbound.linkSetRevision, 3)
        XCTAssertEqual(inbound.items.count, 1)
        let targetRevision = await authority.targetLinkSetRevision(hub.sessionID)
        XCTAssertEqual(targetRevision, 3)
    }

    // MARK: - Observer-scoped inventory

    func testCreationDirectLinkRejectionNamesEitherDirectionRequirement() async throws {
        let authority = makeAuthority()
        let creator = makeEndpoint()
        let inboundObserver = makeEndpoint(windowID: 2)
        let newTarget = makeEndpoint(windowID: 3)
        let noLink = await authority.reserveLink(
            observer: creator, target: newTarget, requiresExistingDirectLink: true
        )
        XCTAssertEqual(noLink, .rejected(.observerHasNoActiveLink))
        let inbound = try await activateLink(authority, observer: inboundObserver, target: creator)
        let admitted = await authority.reserveLink(
            observer: creator, target: newTarget, requiresExistingDirectLink: true
        )
        guard case let .reserved(pending, _) = admitted else {
            return XCTFail("an inbound link should qualify: \(admitted)")
        }
        _ = await authority.revoke(
            linkID: inbound.id, generation: inbound.generation, reason: .userRequested
        )
        let activation = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: newTarget.sessionID),
            sourcePublicationSequence: 1
        )
        XCTAssertEqual(activation, .rejected(.observerHasNoActiveLink))
    }

    func testInventoryAuthorizationIsObserverScopedAndEndsWithTheLastLink() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)

        let ungranted = await authority.authorizeInventory(observerEndpoint: observer)
        XCTAssertEqual(ungranted.failureError, .noActiveLink)

        let grant = try await activateLink(authority, observer: observer, target: target)
        let inventory = try await authority.authorizeInventory(observerEndpoint: observer).get()
        XCTAssertEqual(inventory.items.map(\.targetSessionID), [target.sessionID])
        XCTAssertEqual(inventory.linkSetRevision, 1)
        let createIsNotInventory = await authority.authorizeInventory(
            operation: .monitorCreateLane,
            observerEndpoint: observer
        )
        XCTAssertEqual(createIsNotInventory.failureError, .invalidRequest)

        // The target is not an observer, so it cannot list anything.
        let reversed = await authority.authorizeInventory(observerEndpoint: target)
        XCTAssertEqual(reversed.failureError, .noActiveLink)

        // A targetless operation must never be authorized through the target-bearing lease path.
        let throughTargetPath = await authority.authorize(
            operation: .monitorList,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(throughTargetPath.failureError, .capabilityDenied)

        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let afterFinalRevocation = await authority.authorizeInventory(observerEndpoint: observer)
        XCTAssertEqual(
            afterFinalRevocation.failureError,
            .noActiveLink,
            "after the final revocation `list` is no longer available"
        )
    }

    // MARK: - Authorization fencing

    func testAuthorizeRejectsUngrantedTargetAndNonMonitorOperations() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)

        let unrelated = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: UUID()
        )
        XCTAssertEqual(unrelated.failureError, .noActiveLink)

        // Regression: a second live incarnation of the *same observer session UUID* — another window
        // holding the same session — holds no grant of its own and must be indistinguishable from an
        // unlinked caller at every observer-scoped entry point.
        let duplicateObserverIncarnation = makeEndpoint(
            windowID: observer.windowID + 10,
            sessionID: observer.sessionID
        )
        let duplicateLease = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: duplicateObserverIncarnation,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(
            duplicateLease.failureError,
            .noActiveLink,
            "Knowing the granted session's UUID must not let another incarnation exercise its grant"
        )
        let duplicateAdvertised = await authority.hasActiveOutboundLink(
            observerEndpoint: duplicateObserverIncarnation
        )
        XCTAssertFalse(
            duplicateAdvertised,
            "Tool advertisement is endpoint-scoped, so a duplicate incarnation is never advertised"
        )
        let duplicateInventory = await authority.authorizeInventory(
            observerEndpoint: duplicateObserverIncarnation
        )
        XCTAssertEqual(
            duplicateInventory.failureError,
            .noActiveLink,
            "A duplicate incarnation must not be able to enumerate the granted incarnation's targets"
        )
        let duplicateLinks = await authority.links(forObserverEndpoint: duplicateObserverIncarnation)
        XCTAssertTrue(duplicateLinks.isEmpty)
        let grantedLinks = await authority.links(forObserverEndpoint: observer)
        XCTAssertEqual(
            grantedLinks.items.map(\.targetSessionID),
            [target.sessionID],
            "The granted incarnation keeps its own inventory"
        )

        let reversed = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: target,
            targetSessionID: observer.sessionID
        )
        XCTAssertEqual(reversed.failureError, .noActiveLink, "links are directed and never reciprocal")

        let control = await authority.authorize(
            operation: .runSteer,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(control.failureError, .capabilityDenied, "an oversight grant never authorizes agent_run")
    }

    func testRequestAttentionInverseAuthorizationRequiresExactGrantAndCurrentGeneration() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let firstGrant = try await activateLink(authority, observer: observer, target: target)
        let liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [observer, target]

        let authorization = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: liveEndpoints
        ).get()
        XCTAssertEqual(
            authorization.reference,
            DomainAgentSessionLinkReference(
                linkID: firstGrant.id,
                generation: firstGrant.generation
            )
        )
        XCTAssertEqual(authorization.observer, observer)
        XCTAssertEqual(authorization.target, target)
        XCTAssertNil(authorization.requestedObserverSessionID)
        let observerLinkSetRevision = await authority.observerLinkSetRevision(observer.sessionID)
        let targetLinkSetRevision = await authority.targetLinkSetRevision(target.sessionID)
        XCTAssertEqual(
            authorization.observerLinkSetRevision,
            observerLinkSetRevision
        )
        XCTAssertEqual(
            authorization.targetLinkSetRevision,
            targetLinkSetRevision
        )
        let initialValidation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: liveEndpoints
        )
        XCTAssertNil(initialValidation)

        let unrelatedTarget = makeEndpoint(windowID: 20)
        try await activateLink(authority, observer: observer, target: unrelatedTarget)
        let expandedLiveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [
            observer,
            target,
            unrelatedTarget
        ]
        let staleReducerRevision = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: expandedLiveEndpoints
        )
        XCTAssertEqual(
            staleReducerRevision,
            .denied,
            "an otherwise-current grant cannot mutate a reducer baselined to an older link-set revision"
        )
        let currentAuthorization = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: expandedLiveEndpoints
        ).get()

        let duplicateTargetIncarnation = makeEndpoint(
            windowID: target.windowID + 10,
            sessionID: target.sessionID
        )
        let duplicateRoute = await authority.authorizeRequestAttention(
            requesterEndpoint: duplicateTargetIncarnation,
            liveEndpoints: expandedLiveEndpoints.union([duplicateTargetIncarnation])
        )
        XCTAssertEqual(duplicateRoute.requestAttentionFailure, .denied)

        _ = await authority.revoke(
            linkID: firstGrant.id,
            generation: firstGrant.generation,
            reason: .userRequested
        )
        let revokedValidation = await authority.validateRequestAttentionAuthorization(
            currentAuthorization,
            liveEndpoints: expandedLiveEndpoints
        )
        XCTAssertEqual(
            revokedValidation,
            .denied,
            "a proof cannot survive revocation of its exact link generation"
        )

        let secondGrant = try await activateLink(authority, observer: observer, target: target)
        let successor = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            observerSessionID: observer.sessionID,
            liveEndpoints: expandedLiveEndpoints
        ).get()
        XCTAssertNotEqual(secondGrant.id, firstGrant.id)
        XCTAssertNotEqual(successor.reference, currentAuthorization.reference)
        let successorValidation = await authority.validateRequestAttentionAuthorization(
            successor,
            liveEndpoints: expandedLiveEndpoints
        )
        XCTAssertNil(successorValidation)
    }

    func testRequestAttentionCardinalityIsDecidedAfterStaleEndpointFiltering() async throws {
        let authority = makeAuthority()
        let staleObserver = makeEndpoint(windowID: 1)
        let liveObserver = makeEndpoint(windowID: 2)
        let target = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: staleObserver, target: target)
        let liveGrant = try await activateLink(authority, observer: liveObserver, target: target)
        let filteredLiveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [liveObserver, target]

        let authorization = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: filteredLiveEndpoints
        ).get()
        XCTAssertEqual(authorization.reference.linkID, liveGrant.id)
        XCTAssertEqual(authorization.observer, liveObserver)
        let filteredValidation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: filteredLiveEndpoints
        )
        XCTAssertNil(filteredValidation)

        let explicitlyStale = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            observerSessionID: staleObserver.sessionID,
            liveEndpoints: filteredLiveEndpoints
        )
        XCTAssertEqual(
            explicitlyStale.requestAttentionFailure,
            .denied,
            "zero live matches for an explicit UUID is an indistinguishable denial"
        )

        let bothLive: Set<DomainAgentSessionLinkEndpointIdentity> = [staleObserver, liveObserver, target]
        let ambiguousValidation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: bothLive
        )
        XCTAssertEqual(
            ambiguousValidation,
            .ambiguousObserver(
                candidateObserverSessionIDs: [staleObserver.sessionID, liveObserver.sessionID]
                    .sorted { $0.uuidString < $1.uuidString },
                omittedCandidateCount: 0
            ),
            "validation must repeat omitted-selector cardinality when a stale grant becomes live"
        )
        let ambiguous = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: bothLive
        )
        guard case let .ambiguousObserver(candidateIDs, omittedCount) = ambiguous.requestAttentionFailure
        else { return XCTFail("Expected bounded omitted-selector ambiguity") }
        XCTAssertEqual(
            candidateIDs,
            [staleObserver.sessionID, liveObserver.sessionID].sorted {
                $0.uuidString < $1.uuidString
            }
        )
        XCTAssertEqual(omittedCount, 0)
    }

    func testRequestAttentionExplicitObserverUUIDWithTwoLiveIncarnationsIsAmbiguous() async throws {
        let authority = makeAuthority()
        let sharedObserverSessionID = UUID()
        let firstObserver = makeEndpoint(windowID: 1, sessionID: sharedObserverSessionID)
        let secondObserver = makeEndpoint(windowID: 2, sessionID: sharedObserverSessionID)
        let target = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: firstObserver, target: target)
        try await activateLink(authority, observer: secondObserver, target: target)
        let liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [
            firstObserver,
            secondObserver,
            target
        ]

        let explicit = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            observerSessionID: sharedObserverSessionID,
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(
            explicit.requestAttentionFailure,
            .ambiguousObserver(
                candidateObserverSessionIDs: [],
                omittedCandidateCount: 0
            ),
            "an explicit ambiguity must not enumerate any observer UUID"
        )

        let omitted = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(
            omitted.requestAttentionFailure,
            .ambiguousObserver(
                candidateObserverSessionIDs: [sharedObserverSessionID],
                omittedCandidateCount: 0
            ),
            "one candidate UUID can still name multiple exact live incarnations"
        )

        let firstOnly: Set<DomainAgentSessionLinkEndpointIdentity> = [firstObserver, target]
        let initiallyUnique = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            observerSessionID: sharedObserverSessionID,
            liveEndpoints: firstOnly
        ).get()
        let lateExplicitAmbiguity = await authority.validateRequestAttentionAuthorization(
            initiallyUnique,
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(
            lateExplicitAmbiguity,
            .ambiguousObserver(
                candidateObserverSessionIDs: [],
                omittedCandidateCount: 0
            ),
            "late explicit ambiguity remains explicit and never enumerates candidates"
        )
    }

    func testRequestAttentionCandidateEnumerationIsSortedDeduplicatedAndBounded() async throws {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 999)
        let uniqueCandidateCount = DomainAgentSessionLinkAuthority
            .requestAttentionObserverCandidateLimit + 3
        var observers: [DomainAgentSessionLinkEndpointIdentity] = []
        var liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [target]

        for index in 0 ..< uniqueCandidateCount {
            let sessionID = try XCTUnwrap(UUID(uuidString: String(
                format: "10000000-0000-0000-0000-%012d",
                uniqueCandidateCount - index
            )))
            let observer = makeEndpoint(windowID: 100 + index, sessionID: sessionID)
            observers.append(observer)
            liveEndpoints.insert(observer)
            try await activateLink(authority, observer: observer, target: target)
        }
        let duplicatedSessionID = try XCTUnwrap(observers.last?.sessionID)
        let duplicateIncarnation = makeEndpoint(
            windowID: 500,
            sessionID: duplicatedSessionID
        )
        liveEndpoints.insert(duplicateIncarnation)
        try await activateLink(authority, observer: duplicateIncarnation, target: target)

        let result = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: liveEndpoints
        )
        guard case let .ambiguousObserver(candidateIDs, omittedCount) = result.requestAttentionFailure
        else { return XCTFail("Expected bounded candidate enumeration") }

        let expectedAll = Array(Set(observers.map(\.sessionID)))
            .sorted { $0.uuidString < $1.uuidString }
        XCTAssertEqual(
            candidateIDs,
            Array(expectedAll.prefix(
                DomainAgentSessionLinkAuthority.requestAttentionObserverCandidateLimit
            ))
        )
        XCTAssertEqual(Set(candidateIDs).count, candidateIDs.count)
        XCTAssertEqual(omittedCount, uniqueCandidateCount - candidateIDs.count)

        let explicitDenial = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            observerSessionID: UUID(),
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(
            explicitDenial.requestAttentionFailure,
            .denied,
            "an explicit zero-match denial must not return the omitted selector's candidates"
        )
    }

    func testRequestAttentionRouteRebindingInvalidatesAuthorization() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let authorization = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: [observer, target]
        ).get()

        let reboundTarget = makeEndpoint(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            sessionID: target.sessionID,
            persistentBindingGeneration: target.persistentBindingGeneration,
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        let reboundTargetValidation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: [observer, reboundTarget]
        )
        XCTAssertEqual(
            reboundTargetValidation,
            .denied
        )
        let reboundRoute = await authority.authorizeRequestAttention(
            requesterEndpoint: reboundTarget,
            observerSessionID: observer.sessionID,
            liveEndpoints: [observer, reboundTarget]
        )
        XCTAssertEqual(
            reboundRoute.requestAttentionFailure,
            .denied,
            "an exact target route must not inherit a previous incarnation's inbound grant"
        )

        let reboundObserver = makeEndpoint(
            windowID: observer.windowID,
            workspaceID: observer.workspaceID,
            tabID: observer.tabID,
            sessionID: observer.sessionID,
            persistentBindingGeneration: observer.persistentBindingGeneration,
            bindingTransitionGeneration: observer.bindingTransitionGeneration + 1
        )
        let reboundObserverValidation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: [reboundObserver, target]
        )
        XCTAssertEqual(
            reboundObserverValidation,
            .denied
        )
    }

    func testRequestAttentionAuthorizationReportsShutdownDistinctly() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let liveEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = [observer, target]
        let authorization = try await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: liveEndpoints
        ).get()

        await authority.beginDrain()

        let rejected = await authority.authorizeRequestAttention(
            requesterEndpoint: target,
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(rejected.requestAttentionFailure, .runtimeShuttingDown)
        let validation = await authority.validateRequestAttentionAuthorization(
            authorization,
            liveEndpoints: liveEndpoints
        )
        XCTAssertEqual(
            validation,
            .runtimeShuttingDown
        )
    }

    func testRevokedGenerationCannotAuthorizeAndRelinkMintsFreshIdentity() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let first = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorRead,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let cursor = try await authority.openReadCursor(
            lease: lease,
            anchor: DomainAgentSessionLinkReadAnchor(itemID: "a", sequenceIndex: 0, sourceItemsRevision: 1),
            direction: .tail
        ).get()

        let revocation = await authority.revoke(
            linkID: first.id,
            generation: first.generation,
            reason: .userRequested
        )
        guard case let .revoked(notice) = revocation else { return XCTFail("expected revocation") }
        XCTAssertEqual(notice.reason, .userRequested)
        XCTAssertEqual(notice.targetSessionID, target.sessionID)

        let repeated = await authority.revoke(
            linkID: first.id,
            generation: first.generation,
            reason: .userRequested
        )
        XCTAssertEqual(repeated, .notFound, "revocation is idempotent and never resurrects")
        let revokedLeaseError = await authority.validate(lease: lease)
        XCTAssertEqual(revokedLeaseError, .linkRevoked)
        let removedModelAuthorization = await authority.authorize(
            operation: .monitorSetModel, observerEndpoint: observer, targetSessionID: target.sessionID
        )
        XCTAssertEqual(removedModelAuthorization, .failure(.noActiveLink), "Derived pair index must remove a revoked grant")

        let second = try await activateLink(authority, observer: observer, target: target)
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertGreaterThan(second.generation, first.generation)
        let newLease = try await authority.authorize(
            operation: .monitorRead,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let staleCursorDisposition = await authority.resolveReadCursor(
            lease: newLease,
            opaqueCursor: cursor.handle
        )
        XCTAssertEqual(staleCursorDisposition, .expired, "an old cursor never attaches to a re-link")
    }

    func testStaleLifecycleInvalidationCannotRemoveNewerLink() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let staleRevision = await authority.snapshot().authorityRevision

        let secondObserver = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: secondObserver, target: target)

        let notices = await authority.invalidate(
            endpoint: target,
            reason: .tabClosed,
            notNewerThanAuthorityRevision: staleRevision
        )
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.observerSessionID, observer.sessionID)
        let survivors = await authority.links(forTarget: target.sessionID)
        XCTAssertEqual(survivors.items.count, 1)
        XCTAssertEqual(survivors.items.first?.observerSessionID, secondObserver.sessionID)
    }

    func testBoundedInvalidationRevokesOlderDirectionButKeepsNewerReverseReservation() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint(), b = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: a, target: b)
        let cutoff = await authority.snapshot().authorityRevision
        guard case let .reserved(reverse, _) = await authority.reserveLink(observer: b, target: a) else {
            return XCTFail("Expected a pending reverse Add")
        }
        let notices = await authority.invalidate(endpoint: b, reason: .tabClosed, notNewerThanAuthorityRevision: cutoff)
        XCTAssertEqual(notices.map(\.observerSessionID), [a.sessionID])
        let result = await authority.activateLink(
            reservation: reverse, initialSnapshot: makeSnapshot(sessionID: a.sessionID), sourcePublicationSequence: 1
        )
        guard case .activated = result else { return XCTFail("The sweep crossed its revision cutoff: \(result)") }
    }

    func testStaleInvalidationDoesNotCancelANewerPendingReservation() async throws {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 2)
        let staleObserver = makeEndpoint(windowID: 1)
        try await activateLink(authority, observer: staleObserver, target: target)
        let staleRevision = await authority.snapshot().authorityRevision

        // A second observer reserves after the stale lifecycle observation was taken.
        let reservation = await authority.reserveLink(observer: makeEndpoint(windowID: 3), target: target)
        guard case let .reserved(pending, _) = reservation else { return XCTFail("expected reservation") }

        let notices = await authority.invalidate(
            endpoint: target,
            reason: .tabClosed,
            notNewerThanAuthorityRevision: staleRevision
        )
        XCTAssertEqual(notices.count, 1, "only the observed generation is revoked")
        let afterStale = await authority.snapshot()
        XCTAssertEqual(afterStale.activeLinkCount, 0)
        XCTAssertEqual(
            afterStale.pendingReservationCount,
            1,
            "a reservation created after the observation must survive it"
        )

        let activation = await authority.activateLink(
            reservation: pending,
            initialSnapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 1
        )
        guard case .activated = activation else {
            return XCTFail("the surviving reservation must still activate, got \(activation)")
        }

        // An unfenced invalidation still cancels everything, including pending reservations.
        let secondReservation = await authority.reserveLink(
            observer: makeEndpoint(windowID: 4),
            target: target
        )
        guard case .reserved = secondReservation else { return XCTFail("expected reservation") }
        _ = await authority.invalidate(endpoint: target, reason: .windowClosed)
        let cleared = await authority.snapshot()
        XCTAssertEqual(cleared.activeLinkCount, 0)
        XCTAssertEqual(cleared.pendingReservationCount, 0)
    }

    func testSessionWindowAndWorkspaceInvalidationHonourTheStalenessFenceForReservations() async throws {
        let authority = makeAuthority()
        let workspaceID = UUID()
        let target = makeEndpoint(windowID: 7, workspaceID: workspaceID)
        try await activateLink(authority, observer: makeEndpoint(windowID: 1), target: target)
        let staleRevision = await authority.snapshot().authorityRevision
        let reservation = await authority.reserveLink(observer: makeEndpoint(windowID: 8), target: target)
        guard case .reserved = reservation else { return XCTFail("expected reservation") }

        _ = await authority.invalidateSession(
            sessionID: target.sessionID,
            reason: .sessionDeleted,
            notNewerThanAuthorityRevision: staleRevision
        )
        var snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.pendingReservationCount, 1)

        _ = await authority.invalidateWindow(
            windowID: 7,
            reason: .windowClosed,
            notNewerThanAuthorityRevision: staleRevision
        )
        snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.pendingReservationCount, 1)

        _ = await authority.invalidateWorkspace(
            workspaceID: workspaceID,
            reason: .workspaceSwitched,
            notNewerThanAuthorityRevision: staleRevision
        )
        snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.pendingReservationCount, 1)

        _ = await authority.invalidateWindow(windowID: 7, reason: .windowClosed)
        snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.pendingReservationCount, 0)
    }

    func testEndpointIncarnationDriftIsInvalidatedExactly() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)

        let rebound = makeEndpoint(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            sessionID: target.sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        let unrelated = await authority.invalidate(endpoint: rebound, reason: .bindingChanged)
        XCTAssertTrue(unrelated.isEmpty, "a different incarnation must not match by session ID alone")

        let exact = await authority.invalidate(endpoint: target, reason: .bindingChanged)
        XCTAssertEqual(exact.count, 1)
        let remaining = await authority.snapshot().activeLinkCount
        XCTAssertEqual(remaining, 0)
    }

    /// A reservation that revokes a stale target incarnation must hand those notices back to the
    /// caller.
    ///
    /// They revoke links belonging to observers that are not party to this call, and the only other
    /// way they reach the app is the `bufferingNewest` change feed — so a dropped event would leave
    /// those observers rendering, and advertising, a link that no longer exists.
    func testReservingOverADriftedTargetSurfacesTheLinksItRevoked() async throws {
        let authority = makeAuthority()
        let dispossessed = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: dispossessed, target: target)

        let rebound = makeEndpoint(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: target.tabID,
            sessionID: target.sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: target.bindingTransitionGeneration + 1
        )
        let reservation = await authority.reserveLink(
            observer: makeEndpoint(windowID: 3),
            target: rebound
        )
        guard case let .reserved(_, collateral) = reservation else {
            return XCTFail("expected reservation, got \(reservation)")
        }
        XCTAssertEqual(collateral.map(\.linkID), [grant.id])
        XCTAssertEqual(collateral.first?.observerSessionID, dispossessed.sessionID)
        XCTAssertEqual(collateral.first?.reason, .targetIdentityDrift)
        let remaining = await authority.snapshot().activeLinkCount
        XCTAssertEqual(remaining, 0, "the drifted incarnation's link is revoked, not carried over")
    }

    func testWindowAndWorkspaceInvalidationRevokeAffectedLinksOnly() async throws {
        let authority = makeAuthority()
        let workspaceID = UUID()
        let observerA = makeEndpoint(windowID: 1, workspaceID: workspaceID)
        let targetA = makeEndpoint(windowID: 2, workspaceID: workspaceID)
        let observerB = makeEndpoint(windowID: 3)
        let targetB = makeEndpoint(windowID: 4)
        try await activateLink(authority, observer: observerA, target: targetA)
        try await activateLink(authority, observer: observerB, target: targetB)

        let windowNotices = await authority.invalidateWindow(windowID: 4, reason: .windowClosed)
        XCTAssertEqual(windowNotices.count, 1)
        XCTAssertEqual(windowNotices.first?.targetSessionID, targetB.sessionID)

        let workspaceNotices = await authority.invalidateWorkspace(
            workspaceID: workspaceID,
            reason: .workspaceSwitched
        )
        XCTAssertEqual(workspaceNotices.count, 1)
        let remaining = await authority.snapshot().activeLinkCount
        XCTAssertEqual(remaining, 0)
    }

    // MARK: - Publication high-water semantics

    func testOutOfOrderPublicationNeverRegressesHighWaterMark() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, sourcePublicationSequence: 5)

        let accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 6
        )
        guard case let .accepted(sequence) = accepted else { return XCTFail("expected accepted") }

        let stale = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle),
            sourcePublicationSequence: 5
        )
        XCTAssertEqual(stale, .stale(currentSourcePublicationSequence: 6))

        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let state = await authority.targetState(for: lease)
        XCTAssertEqual(state?.snapshot.status, .running, "a late task cannot regress status")
        XCTAssertEqual(state?.changeSequence, sequence)
    }

    func testIdleSinceIsAuthorityStampedStableAndRestartsAfterLeavingIdle() async throws {
        let clock = LinkTestClock(Date(timeIntervalSince1970: 1000))
        let authority = makeAuthority(now: { clock.now })
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        _ = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let initialState = await authority.targetState(for: lease)
        let initial = try XCTUnwrap(initialState)
        XCTAssertEqual(initial.snapshot.idleSince, clock.now)
        let initialSequence = initial.changeSequence

        clock.now = Date(timeIntervalSince1970: 2000)
        let idleRefresh = makeSnapshot(sessionID: target.sessionID, displayName: "Renamed")
        guard case .accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: idleRefresh,
            sourcePublicationSequence: 2
        ) else { return XCTFail("Expected idle metadata refresh") }
        let refreshedState = await authority.targetState(for: lease)
        let refreshed = try XCTUnwrap(refreshedState)
        XCTAssertEqual(refreshed.snapshot.idleSince, Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(refreshed.changeSequence, initialSequence + 1)

        clock.now = Date(timeIntervalSince1970: 3000)
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 3
        )
        let runningState = await authority.targetState(for: lease)
        XCTAssertNil(runningState?.snapshot.idleSince)

        clock.now = Date(timeIntervalSince1970: 4000)
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 4
        )
        let restartedIdleState = await authority.targetState(for: lease)
        XCTAssertEqual(restartedIdleState?.snapshot.idleSince, Date(timeIntervalSince1970: 4000))
    }

    func testContextLoadDropsInvalidFiguresAndComputesAnUnclampedPercentage() throws {
        XCTAssertNil(DomainAgentSessionContextLoad(usedTokens: nil, windowTokens: nil, confidence: .exact))
        XCTAssertNil(DomainAgentSessionContextLoad(usedTokens: -1, windowTokens: 0, confidence: .exact))

        let invalidWindow = try XCTUnwrap(
            DomainAgentSessionContextLoad(usedTokens: 500, windowTokens: -10, confidence: .exact)
        )
        XCTAssertEqual(invalidWindow.usedTokens, 500)
        XCTAssertNil(invalidWindow.windowTokens)
        XCTAssertNil(invalidWindow.usedPercent)

        let zero = try XCTUnwrap(
            DomainAgentSessionContextLoad(usedTokens: 0, windowTokens: 200_000, confidence: .exact)
        )
        XCTAssertEqual(zero.usedPercent, 0, "A genuine zero stays zero")
        XCTAssertEqual(
            DomainAgentSessionContextLoad(usedTokens: 1, windowTokens: 3, confidence: .exact)?.usedPercent,
            33.3
        )
        XCTAssertEqual(
            DomainAgentSessionContextLoad(usedTokens: 980_376, windowTokens: 1_000_000, confidence: .exact)?
                .usedPercent,
            98.0
        )
        XCTAssertEqual(
            DomainAgentSessionContextLoad(usedTokens: 1_020_000, windowTokens: 1_000_000, confidence: .exact)?
                .usedPercent,
            102.0
        )
        XCTAssertEqual(DomainAgentSessionContextLoad.Confidence.bestEffort.rawValue, "best_effort")
    }

    func testLaneBoardSurvivesCanonicalizationAndJoinsChangeDetection() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        _ = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let baselineState = await authority.targetState(for: lease)
        let baseline = try XCTUnwrap(baselineState)
        XCTAssertEqual(baseline.snapshot.board, .empty)

        let board = DomainAgentSessionLaneBoard(
            runOutcome: .failed,
            failureReason: .timeout,
            sendBlockers: ["terminal_commit_in_progress"],
            subagentRunning: 1,
            subagentFinished: 2
        )
        guard case .accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, board: board),
            sourcePublicationSequence: 2
        ) else { return XCTFail("A board-only change must publish") }
        let changedState = await authority.targetState(for: lease)
        let changed = try XCTUnwrap(changedState)
        XCTAssertEqual(changed.snapshot.board, board)
        XCTAssertEqual(changed.changeSequence, baseline.changeSequence + 1)
    }

    func testContextLoadSurvivesCanonicalizationAndJoinsChangeDetection() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        _ = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let baselineState = await authority.targetState(for: lease)
        let baseline = try XCTUnwrap(baselineState)
        XCTAssertNil(baseline.snapshot.context)

        func loaded(_ used: Int) -> DomainAgentSessionObservationSnapshot {
            let plain = makeSnapshot(sessionID: target.sessionID)
            return DomainAgentSessionObservationSnapshot(
                sessionID: plain.sessionID,
                displayName: plain.displayName,
                providerDisplayName: plain.providerDisplayName,
                status: plain.status,
                board: .empty,
                idleForSend: plain.idleForSend,
                pendingInteractionKind: plain.pendingInteractionKind,
                latestVisibleAssistantPreview: plain.latestVisibleAssistantPreview,
                visibleRowCount: plain.visibleRowCount,
                lastActivityAt: plain.lastActivityAt,
                context: DomainAgentSessionContextLoad(usedTokens: used, windowTokens: 200_000, confidence: .exact)
            )
        }

        guard case .accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: loaded(150_000),
            sourcePublicationSequence: 2
        ) else { return XCTFail("A newly known load is a snapshot change") }
        let firstState = await authority.targetState(for: lease)
        let first = try XCTUnwrap(firstState)
        XCTAssertEqual(first.snapshot.context?.usedTokens, 150_000)
        XCTAssertEqual(first.snapshot.context?.windowTokens, 200_000)
        XCTAssertEqual(first.changeSequence, baseline.changeSequence + 1)

        guard case .unchanged = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: loaded(150_000),
            sourcePublicationSequence: 3
        ) else { return XCTFail("An identical load is not a change") }

        guard case .accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: loaded(180_000),
            sourcePublicationSequence: 4
        ) else { return XCTFail("A different load is a change") }
        let secondState = await authority.targetState(for: lease)
        let second = try XCTUnwrap(secondState)
        XCTAssertEqual(second.snapshot.context?.usedTokens, 180_000)
        XCTAssertEqual(second.changeSequence, first.changeSequence + 1)
    }

    /// A context-only difference is an ordinary snapshot change: it wakes `until: change`, but it
    /// neither satisfies `idle`/`sendable` for a running target nor restarts an idle target's
    /// `idle_since`.
    func testContextOnlyChangeWakesChangeWaitsButNotIdleOrSendableAndKeepsIdleSince() async throws {
        let clock = LinkTestClock(Date(timeIntervalSince1970: 1000))
        let authority = makeAuthority(now: { clock.now })
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        func withContext(
            _ status: DomainAgentSessionLinkStatus,
            used: Int
        ) -> DomainAgentSessionObservationSnapshot {
            let plain = makeSnapshot(sessionID: target.sessionID, status: status)
            return DomainAgentSessionObservationSnapshot(
                sessionID: plain.sessionID,
                displayName: plain.displayName,
                providerDisplayName: plain.providerDisplayName,
                status: plain.status,
                board: .empty,
                idleForSend: plain.idleForSend,
                pendingInteractionKind: plain.pendingInteractionKind,
                latestVisibleAssistantPreview: plain.latestVisibleAssistantPreview,
                visibleRowCount: plain.visibleRowCount,
                lastActivityAt: plain.lastActivityAt,
                context: DomainAgentSessionContextLoad(usedTokens: used, windowTokens: 200_000, confidence: .exact)
            )
        }

        let baselineState = await authority.targetState(for: lease)
        let cursor = try XCTUnwrap(baselineState?.waitCursor)
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: withContext(.running, used: 120_000),
            sourcePublicationSequence: 2
        )
        let changed = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: cursor)],
            until: .change,
            timeoutSeconds: 0
        )
        XCTAssertEqual(changed.outcome, .changed(sessionID: target.sessionID))
        XCTAssertEqual(changed.targets.first?.snapshot.context?.usedTokens, 120_000)
        for predicate in [DomainAgentSessionLinkWaitPredicate.idle, .sendable] {
            let result = await authority.wait(
                requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
                until: predicate,
                timeoutSeconds: 0
            )
            XCTAssertEqual(result.outcome, .timedOut, "\(predicate)")
        }

        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: withContext(.idle, used: 130_000),
            sourcePublicationSequence: 3
        )
        let idleState = await authority.targetState(for: lease)
        let idleSince = try XCTUnwrap(idleState?.snapshot.idleSince)
        clock.now = Date(timeIntervalSince1970: 2000)
        guard case .accepted = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: withContext(.idle, used: 140_000),
            sourcePublicationSequence: 4
        ) else { return XCTFail("A context-only change on an idle target is a snapshot change") }
        let refreshedState = await authority.targetState(for: lease)
        XCTAssertEqual(refreshedState?.snapshot.idleSince, idleSince, "idle_since is not restarted")
        XCTAssertEqual(refreshedState?.snapshot.context?.usedTokens, 140_000)
    }

    func testSemanticReplayAdvancesPublicationHighWaterWithoutAdvancingChangeSequence() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        _ = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let baselineState = await authority.targetState(for: lease)
        let baseline = try XCTUnwrap(baselineState)

        let replay = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID),
            sourcePublicationSequence: 2
        )
        XCTAssertEqual(replay, .unchanged(changeSequence: baseline.changeSequence))
        let replayedState = await authority.targetState(for: lease)
        XCTAssertEqual(replayedState?.changeSequence, baseline.changeSequence)
        let stale = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 2
        )
        XCTAssertEqual(stale, .stale(currentSourcePublicationSequence: 2))
    }

    func testPublicationFromAMismatchedEndpointIsRejected() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)

        let imposter = makeEndpoint(
            windowID: target.windowID,
            workspaceID: target.workspaceID,
            tabID: UUID(),
            sessionID: target.sessionID
        )
        let disposition = await authority.publishTargetSnapshot(
            endpoint: imposter,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 99
        )
        XCTAssertEqual(disposition, .unknownTarget)
    }

    // MARK: - Wait

    func testWaitCursorResolutionPreservesRequestOrderAndSuccessorBaselines() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targets = [makeEndpoint(windowID: 2), makeEndpoint(windowID: 3)]
        var states: [DomainAgentSessionLinkTargetState] = []
        for target in targets {
            try await activateLink(authority, observer: observer, target: target, status: .running)
            try await states.append(pollState(authority, observer: observer, target: target))
        }
        let orderedStates = Array(states.reversed())
        let resolved = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: orderedStates.map(\.waitCursor)
        ).get()
        XCTAssertEqual(resolved, targets.reversed().map(\.sessionID))
        _ = await authority.publishTargetSnapshot(
            endpoint: targets[0],
            snapshot: makeSnapshot(sessionID: targets[0].sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        var requests: [DomainAgentSessionLinkWaitRequest] = []
        for (sessionID, state) in zip(resolved, orderedStates) {
            let lease = try await authority.authorize(
                operation: .monitorWait, observerEndpoint: observer, targetSessionID: sessionID
            ).get()
            requests.append(.init(lease: lease, cursor: state.waitCursor))
        }
        let changed = await authority.wait(requests: requests, until: .change, timeoutSeconds: 0)
        XCTAssertEqual(changed.outcome, .changed(sessionID: targets[0].sessionID))
        XCTAssertEqual(changed.targets.map(\.sessionID), resolved)
        let successors = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: changed.targets.map(\.waitCursor)
        ).get()
        XCTAssertEqual(successors, resolved)
    }

    func testWaitCursorResolutionRejectsForeignAndReboundObserverHandlesAtomically() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let state = try await pollState(authority, observer: observer, target: target)
        let otherObservers = [
            makeEndpoint(windowID: 3),
            makeEndpoint(windowID: 4, sessionID: observer.sessionID),
            makeEndpoint(
                windowID: observer.windowID, workspaceID: observer.workspaceID,
                tabID: observer.tabID, sessionID: observer.sessionID,
                persistentBindingGeneration: observer.persistentBindingGeneration,
                bindingTransitionGeneration: observer.bindingTransitionGeneration + 1
            ),
            makeEndpoint(
                windowID: observer.windowID, workspaceID: observer.workspaceID,
                tabID: observer.tabID, sessionID: observer.sessionID
            )
        ]
        for other in otherObservers {
            try await activateLink(authority, observer: other, target: target)
            let otherState = try await pollState(authority, observer: other, target: target)
            let borrowed = await authority.resolveWaitCursorTargets(
                observerEndpoint: other, cursors: [state.waitCursor]
            )
            XCTAssertEqual(borrowed.failureError, .cursorExpired)
            let mixed = await authority.resolveWaitCursorTargets(
                observerEndpoint: observer, cursors: [state.waitCursor, otherState.waitCursor]
            )
            XCTAssertEqual(mixed.failureError, .cursorExpired, "A foreign cursor must not expose the valid sibling")
        }
        let original = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        ).get()
        XCTAssertEqual(original, [target.sessionID])
    }

    func testWaitCursorResolutionDoesNotRenewOrConsumeRetention() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let oldest = try await pollState(authority, observer: observer, target: target)
        for _ in 1 ..< DomainAgentSessionLinkAuthority.waitCursorsPerLinkLimit {
            _ = try await pollState(authority, observer: observer, target: target)
        }
        let before = await authority.snapshot().authorityRevision
        for _ in 0 ... DomainAgentSessionLinkAuthority.waitCursorsPerLinkLimit {
            let resolved = try await authority.resolveWaitCursorTargets(
                observerEndpoint: observer, cursors: [oldest.waitCursor]
            ).get()
            XCTAssertEqual(resolved, [target.sessionID])
        }
        let after = await authority.snapshot().authorityRevision
        XCTAssertEqual(after, before)
        let newest = try await pollState(authority, observer: observer, target: target)
        let evicted = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [oldest.waitCursor]
        )
        XCTAssertEqual(evicted.failureError, .cursorExpired, "Lookup must not renew the oldest handle")
        let current = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [newest.waitCursor]
        ).get()
        XCTAssertEqual(current, [target.sessionID])
    }

    func testWaitCursorResolutionRejectsOldLinkAndTargetIncarnations() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)
        let original = try await pollState(authority, observer: observer, target: target)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let revoked = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [original.waitCursor]
        )
        XCTAssertEqual(revoked.failureError, .cursorExpired)
        try await activateLink(authority, observer: observer, target: target)
        let relinked = try await pollState(authority, observer: observer, target: target)
        let oldGeneration = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [relinked.waitCursor, original.waitCursor]
        )
        XCTAssertEqual(oldGeneration.failureError, .cursorExpired)
        let replacement = makeEndpoint(windowID: 3, sessionID: target.sessionID)
        try await activateLink(authority, observer: observer, target: replacement)
        let current = try await pollState(authority, observer: observer, target: replacement)
        let oldIncarnation = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [relinked.waitCursor]
        )
        XCTAssertEqual(oldIncarnation.failureError, .cursorExpired)
        let resolved = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [current.waitCursor]
        ).get()
        XCTAssertEqual(resolved, [target.sessionID])
    }

    func testWaitCursorResolutionRequiresCurrentWaitCapability() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, capabilities: [.poll])
        let state = try await pollState(authority, observer: observer, target: target)
        let denied = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        )
        XCTAssertEqual(denied.failureError, .cursorExpired)
        let elevation = DomainAgentSessionLinkCapabilityElevation()
        await authority.installCapabilityElevation(elevation)
        elevation.elevate(observer: observer.sessionID)
        let allowed = try await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        ).get()
        XCTAssertEqual(allowed, [target.sessionID])
        elevation.revokeAll()
        let revoked = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        )
        XCTAssertEqual(revoked.failureError, .cursorExpired)
    }

    func testInboundManagePresentationProofExpiresBeforeLinkCleanup() async throws {
        let clock = LinkTestClock(Date(timeIntervalSince1970: 1000))
        let authority = makeAuthority(now: { clock.now })
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        var scopes = DomainDelegationScopeAuthority()
        let scope = try scopes.grant(.init(
            granteeSessionID: observer.sessionID, kind: .session(targetSessionID: target.sessionID),
            capabilities: [.observe, .control, .restructure], guardrails: .init(expiresAt: Date(timeIntervalSince1970: 1100))
        ), scopeID: UUID(), now: clock.now).get()
        let consent = DomainDelegationScopeLinkConsent()
        consent.replace([scope.grant])
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)
        try await activateLink(authority, observer: observer, target: target, sourceScopeID: scope.id)
        let proofs = await authority.inboundManagePresentationProofs(targetEndpoint: target)
        XCTAssertEqual(proofs.count, 1)
        let proof = try XCTUnwrap(proofs.first)
        XCTAssertTrue(try proof.withAuthorization { true })
        clock.now = Date(timeIntervalSince1970: 1200)
        XCTAssertThrowsError(try proof.withAuthorization { XCTFail("Expired consent must not suppress reveal") })
        let expired = await authority.inboundManagePresentationProofs(targetEndpoint: target)
        XCTAssertTrue(expired.isEmpty)
        let activeCount = await authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 1, "Presentation does not clean up expired links")
    }

    func testWaitCursorResolutionLosesScopeConsentBeforeLinkCleanup() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        var scopes = DomainDelegationScopeAuthority()
        let scope = try scopes.grant(.init(
            granteeSessionID: observer.sessionID, kind: .session(targetSessionID: target.sessionID),
            capabilities: [.observe, .control, .restructure], guardrails: .init()
        ), scopeID: UUID(), now: Date(timeIntervalSince1970: 1000)).get()
        let consent = DomainDelegationScopeLinkConsent()
        consent.replace([scope.grant])
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)
        try await activateLink(authority, observer: observer, target: target, sourceScopeID: scope.id)
        let state = try await pollState(authority, observer: observer, target: target)
        let wakeCommit = await authority.outboundGrantCommit(observerEndpoint: observer)
        XCTAssertEqual(wakeCommit.withLiveGrant { true }, true)
        consent.replace([])
        XCTAssertNil(wakeCommit.withLiveGrant { XCTFail("Lost source consent must refuse before physical cleanup") })
        let activeCount = await authority.snapshot().activeLinkCount
        XCTAssertEqual(activeCount, 1, "The source-consent fence precedes physical link cleanup")
        let expired = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        )
        XCTAssertEqual(expired.failureError, .cursorExpired)
    }

    func testWaitCursorResolutionRejectsInvalidBatchShapes() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let first = try await pollState(authority, observer: observer, target: target)
        let second = try await pollState(authority, observer: observer, target: target)
        let oversized = (0 ... DomainAgentSessionLinkAuthority.waitFanOutLimit).map { "w_unknown_\($0)" }
        for cursors in [[], [first.waitCursor, first.waitCursor], [first.waitCursor, second.waitCursor], oversized] {
            let rejected = await authority.resolveWaitCursorTargets(observerEndpoint: observer, cursors: cursors)
            XCTAssertEqual(rejected.failureError, .invalidRequest)
        }
        let unknown = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [first.waitCursor, "w_unknown"]
        )
        XCTAssertEqual(unknown.failureError, .cursorExpired)
    }

    func testWaitReturnsImmediatelyWhenChangeAlreadyAdvancedAndOnZeroTimeout() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let waitLease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let baseline = await authority.targetState(for: waitLease)
        let cursor = try XCTUnwrap(baseline?.waitCursor)

        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        let changed = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: waitLease, cursor: cursor)],
            until: .change,
            timeoutSeconds: 30
        )
        XCTAssertEqual(changed.outcome, .changed(sessionID: target.sessionID))
        XCTAssertEqual(changed.targets.count, 1)

        let successor = try XCTUnwrap(changed.targets.first?.waitCursor)
        let timedOut = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: waitLease, cursor: successor)],
            until: .change,
            timeoutSeconds: 0
        )
        XCTAssertEqual(timedOut.outcome, .timedOut)
        XCTAssertEqual(timedOut.targets.count, 1, "timeout is a disposition and still carries cursors")
    }

    func testWaitUntilIdleResolvesImmediatelyForAnAlreadyIdleTarget() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .idle)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let result = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .idle,
            timeoutSeconds: 30
        )
        XCTAssertEqual(result.outcome, .idle(sessionID: target.sessionID))
    }

    /// `until: idle` is satisfied by a target `send` will still refuse, which is what turns the
    /// documented "wait for idle, then send" recipe into a `send` -> `target_not_idle` -> `wait` loop.
    /// `until: sendable` is the predicate that actually matches the send precondition.
    func testWaitUntilSendableIgnoresAStatusIdleTargetThatIsNotSendReady() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        // Status-idle, no pending interaction, but not yet admissible for a send.
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle, idleForSend: false),
            sourcePublicationSequence: 2
        )
        let idleWait = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .idle,
            timeoutSeconds: 0
        )
        XCTAssertEqual(idleWait.outcome, .idle(sessionID: target.sessionID))

        let sendableWait = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .sendable,
            timeoutSeconds: 0
        )
        XCTAssertEqual(sendableWait.outcome, .timedOut, "send-readiness must not be implied by idle")

        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle),
            sourcePublicationSequence: 3
        )
        let ready = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .sendable,
            timeoutSeconds: 0
        )
        XCTAssertEqual(ready.outcome, .idle(sessionID: target.sessionID))
    }

    func testParkedWaitWakesOnPublicationWithoutPolling() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .change,
            timeoutSeconds: 30
        )
        try await waitUntilParked(authority, count: 1)
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        let result = await pending
        XCTAssertEqual(result.outcome, .changed(sessionID: target.sessionID))
        let parked = await authority.snapshot().parkedWaiterCount
        XCTAssertEqual(parked, 0)
    }

    func testRevocationWakesParkedWaitWithTerminalReason() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .change,
            timeoutSeconds: 30
        )
        try await waitUntilParked(authority, count: 1)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .tabClosed)
        let result = await pending
        guard case let .revoked(notice) = result.outcome else {
            return XCTFail("expected terminal revocation, got \(result.outcome)")
        }
        XCTAssertEqual(notice.reason, .tabClosed)
    }

    func testSecondWaitOnALinkGenerationIsRejectedAndReservesNoSlots() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targetA = makeEndpoint(windowID: 2)
        let targetB = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: observer, target: targetA, status: .running)
        try await activateLink(authority, observer: observer, target: targetB, status: .running)
        let leaseA = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetA.sessionID
        ).get()
        let leaseB = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetB.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil)],
            until: .change,
            timeoutSeconds: 30
        )
        try await waitUntilParked(authority, count: 1)

        let conflict = await authority.wait(
            requests: [
                DomainAgentSessionLinkWaitRequest(lease: leaseB, cursor: nil),
                DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil)
            ],
            until: .change,
            timeoutSeconds: 30
        )
        XCTAssertEqual(conflict.outcome, .waitAlreadyPending(conflictingSessionID: targetA.sessionID))
        XCTAssertTrue(conflict.targets.isEmpty)
        let parkedAfterConflict = await authority.snapshot().parkedWaiterCount
        XCTAssertEqual(
            parkedAfterConflict,
            1,
            "a rejected multi-target registration reserves no slot on any link"
        )

        // The free sibling link is still waitable, proving no partial reservation leaked.
        let siblingOnly = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: leaseB, cursor: nil)],
            until: .change,
            timeoutSeconds: 0
        )
        XCTAssertEqual(siblingOnly.outcome, .timedOut)

        _ = await authority.publishTargetSnapshot(
            endpoint: targetA,
            snapshot: makeSnapshot(sessionID: targetA.sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        _ = await pending
    }

    func testMultiTargetWaitRemovesAggregateRegistrationFromEverySibling() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targetA = makeEndpoint(windowID: 2)
        let targetB = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: observer, target: targetA, status: .running)
        try await activateLink(authority, observer: observer, target: targetB, status: .running)
        let leaseA = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetA.sessionID
        ).get()
        let leaseB = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetB.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [
                DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil),
                DomainAgentSessionLinkWaitRequest(lease: leaseB, cursor: nil)
            ],
            until: .change,
            timeoutSeconds: 30
        )
        try await waitUntilParked(authority, count: 1)
        _ = await authority.publishTargetSnapshot(
            endpoint: targetB,
            snapshot: makeSnapshot(sessionID: targetB.sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        let result = await pending
        XCTAssertEqual(result.outcome, .changed(sessionID: targetB.sessionID))
        XCTAssertEqual(result.targets.map(\.sessionID), [targetA.sessionID, targetB.sessionID])

        // Both slots must be free again; otherwise the sibling link would stay wedged.
        let reuse = await authority.wait(
            requests: [
                DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil),
                DomainAgentSessionLinkWaitRequest(lease: leaseB, cursor: nil)
            ],
            until: .change,
            timeoutSeconds: 0
        )
        XCTAssertEqual(reuse.outcome, .timedOut)
    }

    func testLocalInputBeforeWaitRefusesOldGenerationButAllowsSameRunNewWait() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let requests = [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)]
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 1))
        let old = await authority.wait(
            requests: requests,
            timeoutSeconds: 0,
            observerInput: .init(endpoint: observer, generation: 0)
        )
        XCTAssertEqual(old.outcome, .cancelled)
        XCTAssertTrue(old.interruptedByLocalInput)
        let current = await authority.wait(
            requests: requests,
            timeoutSeconds: 0,
            observerInput: .init(endpoint: observer, generation: 1)
        )
        XCTAssertEqual(current.outcome, .timedOut)
        XCTAssertFalse(current.interruptedByLocalInput)
    }

    func testLocalInputDuringAggregateWaitReleasesSiblingsAndNewGenerationCanPark() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targets = [makeEndpoint(windowID: 2), makeEndpoint(windowID: 3)]
        var requests: [DomainAgentSessionLinkWaitRequest] = []
        for target in targets {
            try await activateLink(authority, observer: observer, target: target, status: .running)
            let lease = try await authority.authorize(
                operation: .monitorWait, observerEndpoint: observer, targetSessionID: target.sessionID
            ).get()
            requests.append(.init(lease: lease, cursor: nil))
        }
        let frozenRequests = requests
        let old = Task { await authority.wait(
            requests: frozenRequests,
            timeoutSeconds: 30,
            observerInput: .init(endpoint: observer, generation: 0)
        ) }
        try await waitUntilParked(authority, count: 1)
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 1))
        let result = await old.value
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertTrue(result.interruptedByLocalInput)
        let next = Task { await authority.wait(
            requests: frozenRequests,
            timeoutSeconds: 30,
            observerInput: .init(endpoint: observer, generation: 1)
        ) }
        try await waitUntilParked(authority, count: 1)
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 2))
        let nextResult = await next.value
        XCTAssertEqual(nextResult.outcome, .cancelled)
    }

    func testRevocationWinsBeforeLocalInputAndDoesNotChangeOtherEndpoint() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let other = makeEndpoint(sessionID: observer.sessionID)
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait, observerEndpoint: observer, targetSessionID: target.sessionID
        ).get()
        let task = Task { await authority.wait(
            requests: [.init(lease: lease, cursor: nil)],
            timeoutSeconds: 30,
            observerInput: .init(endpoint: observer, generation: 0)
        ) }
        try await waitUntilParked(authority, count: 1)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        await authority.acceptLocalInput(.init(endpoint: other, generation: 1))
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 1))
        let result = await task.value
        guard case .revoked = result.outcome else { return XCTFail("Revocation already resolved the waiter") }
        XCTAssertFalse(result.interruptedByLocalInput)
    }

    func testInputForReboundEndpointDoesNotReleaseOriginalWait() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let replacement = makeEndpoint(sessionID: observer.sessionID)
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let waiter = Task { await authority.wait(
            requests: [.init(lease: lease, cursor: nil)],
            timeoutSeconds: 30,
            observerInput: .init(endpoint: observer, generation: 0)
        ) }
        try await waitUntilParked(authority, count: 1)
        await authority.acceptLocalInput(.init(endpoint: replacement, generation: 1))
        let count = await authority.snapshot().parkedWaiterCount
        XCTAssertEqual(count, 1)
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 1))
        let result = await waiter.value
        XCTAssertTrue(result.interruptedByLocalInput)
    }

    func testInputAfterCompletedWaitDoesNotChangeResultOrInterruptAnotherEndpoint() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let other = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        try await activateLink(authority, observer: other, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let otherLease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: other,
            targetSessionID: target.sessionID
        ).get()
        let completed = await authority.wait(
            requests: [.init(lease: lease, cursor: nil)],
            timeoutSeconds: 0,
            observerInput: .init(endpoint: observer, generation: 0)
        )
        let unrelated = Task { await authority.wait(
            requests: [.init(lease: otherLease, cursor: nil)],
            timeoutSeconds: 30,
            observerInput: .init(endpoint: other, generation: 0)
        ) }
        try await waitUntilParked(authority, count: 1)
        await authority.acceptLocalInput(.init(endpoint: observer, generation: 1))
        XCTAssertEqual(completed.outcome, .timedOut)
        let parked = await authority.snapshot().parkedWaiterCount
        XCTAssertEqual(parked, 1)
        unrelated.cancel()
        let result = await unrelated.value
        XCTAssertEqual(result.outcome, .cancelled)
        XCTAssertFalse(result.interruptedByLocalInput)
    }

    func testForgedOrStaleWaitCursorIsRejected() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let forged = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: "w_forged")],
            until: .change,
            timeoutSeconds: 5
        )
        XCTAssertEqual(forged.outcome, .cursorExpired(sessionID: target.sessionID))
        XCTAssertTrue(forged.targets.isEmpty)
    }

    func testWaitRejectsEmptyDuplicateAndOversizedFanOut() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let empty = await authority.wait(requests: [], until: .change, timeoutSeconds: 5)
        XCTAssertEqual(empty.outcome, .invalidRequest)

        let duplicated = await authority.wait(
            requests: [
                DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil),
                DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)
            ],
            until: .change,
            timeoutSeconds: 5
        )
        XCTAssertEqual(duplicated.outcome, .invalidRequest)

        let oversized = Array(
            repeating: DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil),
            count: DomainAgentSessionLinkAuthority.waitFanOutLimit + 1
        )
        let rejected = await authority.wait(requests: oversized, until: .change, timeoutSeconds: 5)
        XCTAssertEqual(rejected.outcome, .invalidRequest)
    }

    func testMultiTargetResponsesAlwaysCarryOneOrderedEntryPerAuthorizedTarget() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targets = [makeEndpoint(windowID: 2), makeEndpoint(windowID: 3), makeEndpoint(windowID: 4)]
        var leases: [DomainAgentSessionLinkLease] = []
        for target in targets {
            try await activateLink(authority, observer: observer, target: target, status: .running)
            try await leases.append(authority.authorize(
                operation: .monitorWait,
                observerEndpoint: observer,
                targetSessionID: target.sessionID
            ).get())
        }
        // Deliberately not in link-creation order: the response must follow request order.
        let requestOrder = [leases[2], leases[0], leases[1]]
        let expectedOrder = [targets[2].sessionID, targets[0].sessionID, targets[1].sessionID]
        let requests = requestOrder.map { DomainAgentSessionLinkWaitRequest(lease: $0, cursor: nil) }

        let timedOut = await authority.wait(requests: requests, until: .change, timeoutSeconds: 0)
        XCTAssertEqual(timedOut.outcome, .timedOut)
        XCTAssertEqual(timedOut.targets.map(\.sessionID), expectedOrder)

        async let pending = authority.wait(requests: requests, until: .change, timeoutSeconds: 30)
        try await waitUntilParked(authority, count: 1)
        _ = await authority.publishTargetSnapshot(
            endpoint: targets[1],
            snapshot: makeSnapshot(sessionID: targets[1].sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        let woken = await pending
        XCTAssertEqual(woken.outcome, .changed(sessionID: targets[1].sessionID))
        XCTAssertEqual(
            woken.targets.map(\.sessionID),
            expectedOrder,
            "a wake must still carry a successor cursor for every authorized target"
        )
        XCTAssertEqual(Set(woken.targets.map(\.waitCursor)).count, expectedOrder.count)
    }

    func testSiblingRevocationDuringMultiTargetWaitYieldsATerminalDispositionNotPartialRows() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let targetA = makeEndpoint(windowID: 2)
        let targetB = makeEndpoint(windowID: 3)
        try await activateLink(authority, observer: observer, target: targetA, status: .running)
        let grantB = try await activateLink(authority, observer: observer, target: targetB, status: .running)
        let leaseA = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetA.sessionID
        ).get()
        let leaseB = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: targetB.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [
                DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil),
                DomainAgentSessionLinkWaitRequest(lease: leaseB, cursor: nil)
            ],
            until: .change,
            timeoutSeconds: 30
        )
        try await waitUntilParked(authority, count: 1)
        _ = await authority.revoke(linkID: grantB.id, generation: grantB.generation, reason: .tabClosed)

        let result = await pending
        guard case let .revoked(notice) = result.outcome else {
            return XCTFail("expected an explicit terminal disposition, got \(result.outcome)")
        }
        XCTAssertEqual(notice.targetSessionID, targetB.sessionID)
        XCTAssertTrue(
            result.targets.isEmpty,
            "a terminal disposition must not ship a partial successor set that silently drops a target"
        )

        // The surviving sibling link is still fully usable, proving no slot or row leaked.
        let survivor = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: leaseA, cursor: nil)],
            until: .change,
            timeoutSeconds: 0
        )
        XCTAssertEqual(survivor.outcome, .timedOut)
        XCTAssertEqual(survivor.targets.map(\.sessionID), [targetA.sessionID])
    }

    // MARK: - Timeout conversion

    func testTimeoutConversionSaturatesBelowUInt64MaxInsteadOfTrapping() {
        // `Double(UInt64.max)` rounds up to exactly 2^64, so clamping seconds against it and then
        // multiplying yields a Double that traps on conversion. These inputs all reach that path.
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(.infinity), 0)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(.nan), 0)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(0), 0)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(-5), 0)
        XCTAssertEqual(
            DomainAgentWaitTimeout.nanoseconds(.greatestFiniteMagnitude),
            UInt64.max
        )
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(Double(UInt64.max)), UInt64.max)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(1e300), UInt64.max)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(1), 1_000_000_000)
        XCTAssertEqual(DomainAgentWaitTimeout.nanoseconds(0.0000000001), 1)
    }

    func testExpiredIngressDeadlinePollsWithoutReservingTheWaiter() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let result = await authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            timeoutSeconds: 1,
            deadline: ContinuousClock.now.advanced(by: .seconds(-1))
        )
        XCTAssertEqual(result.outcome, .timedOut)
        XCTAssertEqual(result.targets.map(\.sessionID), [target.sessionID])
    }

    func testWaitWithAnAbsurdTimeoutParksInsteadOfTrapping() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        async let pending = authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .change,
            timeoutSeconds: .greatestFiniteMagnitude
        )
        try await waitUntilParked(authority, count: 1)
        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .idle),
            sourcePublicationSequence: 2
        )
        let result = await pending
        XCTAssertEqual(result.outcome, .changed(sessionID: target.sessionID))
    }

    func testLocalInputReadDisclosureProofIsExactAtomicAndHasNoReadCursorSideEffects() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let first = makeEndpoint(windowID: 2)
        let second = makeEndpoint(windowID: 3)
        let a = try await activateLink(authority, observer: observer, target: first)
        let b = try await activateLink(authority, observer: observer, target: second)
        let requirements = [
            DomainAgentSessionReadDisclosureRequirement(observer: observer, target: first, reference: .init(linkID: a.id, generation: a.generation)),
            DomainAgentSessionReadDisclosureRequirement(observer: observer, target: second, reference: .init(linkID: b.id, generation: b.generation))
        ]
        let before = await authority.snapshot()
        let allowed = await authority.validateReadDisclosures(requirements)
        XCTAssertTrue(allowed)
        let after = await authority.snapshot()
        XCTAssertEqual(after, before, "batch proof mints neither public cursors nor observations")
        let lease = try await authority.authorize(operation: .monitorRead, observerEndpoint: observer, targetSessionID: first.sessionID).get()
        let leaseFailure = await authority.validate(lease: lease)
        XCTAssertNil(leaseFailure)
        _ = await authority.revoke(linkID: b.id, generation: b.generation, reason: .userRequested)
        let partial = await authority.validateReadDisclosures(requirements)
        XCTAssertFalse(partial, "one revoked requirement withholds the entire decoration")
        let replaced = try await activateLink(authority, observer: observer, target: second)
        let relink = await authority.validateReadDisclosures(requirements)
        XCTAssertFalse(relink, "regrant is not equivalent to the captured reference")
        let fresh = DomainAgentSessionReadDisclosureRequirement(observer: observer, target: second, reference: .init(linkID: replaced.id, generation: replaced.generation))
        let rebound = DomainAgentSessionReadDisclosureRequirement(observer: makeEndpoint(sessionID: observer.sessionID), target: second, reference: fresh.reference)
        let reboundAllowed = await authority.validateReadDisclosures([fresh, rebound])
        XCTAssertFalse(reboundAllowed)
        await authority.beginDrain()
        let draining = await authority.validateReadDisclosures([fresh])
        XCTAssertFalse(draining)
        await authority.finishShutdown()
        let shutdown = await authority.validateReadDisclosures([fresh])
        XCTAssertFalse(shutdown)
    }

    // MARK: - Read cursors

    func testReadCursorRoundTripEvictionAndCapabilityFencing() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let readLease = try await authority.authorize(
            operation: .monitorRead,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let anchor = DomainAgentSessionLinkReadAnchor(
            itemID: "row-1",
            sequenceIndex: 4,
            sourceItemsRevision: 12
        )
        let first = try await authority.openReadCursor(lease: readLease, anchor: anchor, direction: .tail).get()
        let waitTarget = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [first.handle]
        )
        XCTAssertEqual(waitTarget.failureError, .cursorExpired, "A read cursor cannot route a wait")
        guard case let .resolved(resolved) = await authority.resolveReadCursor(
            lease: readLease,
            opaqueCursor: first.handle
        ) else {
            return XCTFail("expected resolved cursor")
        }
        XCTAssertEqual(resolved.anchor, anchor)
        XCTAssertEqual(resolved.direction, .tail)

        let pollLease = try await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let pollLeaseDisposition = await authority.resolveReadCursor(
            lease: pollLease,
            opaqueCursor: first.handle
        )
        XCTAssertEqual(pollLeaseDisposition, .expired, "a poll lease never resolves a read cursor")

        for index in 0 ..< DomainAgentSessionLinkAuthority.readCursorsPerLinkLimit {
            _ = try await authority.openReadCursor(
                lease: readLease,
                anchor: DomainAgentSessionLinkReadAnchor(
                    itemID: "row-\(index)",
                    sequenceIndex: index,
                    sourceItemsRevision: nil
                ),
                direction: .start
            ).get()
        }
        let evictedDisposition = await authority.resolveReadCursor(
            lease: readLease,
            opaqueCursor: first.handle
        )
        XCTAssertEqual(
            evictedDisposition,
            .expired,
            "the oldest cursor is LRU-evicted and reports cursor_expired"
        )
    }

    // MARK: - Send reservations

    func testSendIdempotencyDuplicateConflictAndInProgressSemantics() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let first = await authority.beginSend(lease: lease, idempotencyKey: "k1", messageDigest: "d1")
        guard case let .reserved(reservation) = first else { return XCTFail("expected reservation") }

        let sameDigest = await authority.beginSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d1"
        )
        XCTAssertEqual(sameDigest, .inProgress)
        let differentDigest = await authority.beginSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d2"
        )
        XCTAssertEqual(
            differentDigest,
            .conflict,
            "the same key with a different digest never replays or delivers either payload"
        )

        let commit = await authority.commitSendAuthorization(
            reservation: reservation,
            linkGeneration: reservation.linkGeneration
        )
        XCTAssertEqual(commit, .committed)
        let receipt = DomainAgentSessionLinkSendReceipt(
            targetSessionID: target.sessionID,
            targetItemID: "item-1",
            acceptedAt: Date(timeIntervalSince1970: 42),
            deliveryState: .runStarted,
            resultingRunState: "running"
        )
        await authority.completeSend(reservation: reservation, receipt: receipt)

        let replay = await authority.beginSend(lease: lease, idempotencyKey: "k1", messageDigest: "d1")
        guard case let .duplicate(stored) = replay else { return XCTFail("expected duplicate receipt") }
        XCTAssertTrue(stored.duplicate)
        XCTAssertEqual(stored.targetItemID, "item-1")
        XCTAssertEqual(stored.deliveryState, .runStarted)

        // A new key permits an intentional repeat of the same message.
        let repeated = await authority.beginSend(lease: lease, idempotencyKey: "k2", messageDigest: "d1")
        guard case .reserved = repeated else { return XCTFail("expected a fresh reservation") }
    }

    /// Queued admission has to learn what the ledger already holds for a key *before* it resolves a
    /// workflow, and without reserving: a reservation held for a message that will not be delivered
    /// until the target next becomes sendable would occupy the in-flight ceiling for that whole time.
    func testSendLedgerProbeReportsStoredOutcomesWithoutReservingASlot() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        let unused = await authority.probeSend(lease: lease, idempotencyKey: "k1", messageDigest: "d1")
        XCTAssertEqual(unused, .unused)
        let idleSnapshot = await authority.snapshot()
        XCTAssertEqual(
            idleSnapshot.inFlightSendCount,
            0,
            "probing must not reserve; a queued message can wait for hours"
        )

        guard case let .reserved(reservation) = await authority.beginSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d1"
        ) else { return XCTFail("expected reservation") }
        let inProgress = await authority.probeSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d1"
        )
        XCTAssertEqual(inProgress, .inProgress)
        let conflict = await authority.probeSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d2"
        )
        XCTAssertEqual(conflict, .conflict)

        _ = await authority.commitSendAuthorization(
            reservation: reservation,
            linkGeneration: reservation.linkGeneration
        )
        let receipt = DomainAgentSessionLinkSendReceipt(
            targetSessionID: target.sessionID,
            targetItemID: "item-1",
            acceptedAt: Date(timeIntervalSince1970: 42),
            deliveryState: .runStarted,
            resultingRunState: "running"
        )
        await authority.completeSend(reservation: reservation, receipt: receipt)

        guard case let .duplicate(stored) = await authority.probeSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d1"
        ) else { return XCTFail("expected the stored receipt") }
        XCTAssertTrue(stored.duplicate)
        XCTAssertEqual(stored.targetItemID, "item-1")
        let settledSnapshot = await authority.snapshot()
        XCTAssertEqual(
            settledSnapshot.inFlightSendCount,
            0,
            "no probe on any path may leave a slot behind"
        )
    }

    /// An indeterminate tombstone must never read as an undelivered retry, on the probe exactly as on
    /// `beginSend`: the row may be on disk, so re-queuing the key could duplicate it.
    func testSendLedgerProbeReportsAnIndeterminateTombstoneRatherThanADuplicate() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        guard case let .reserved(reservation) = await authority.beginSend(
            lease: lease,
            idempotencyKey: "k1",
            messageDigest: "d1"
        ) else { return XCTFail("expected reservation") }
        _ = await authority.commitSendAuthorization(
            reservation: reservation,
            linkGeneration: reservation.linkGeneration
        )
        await authority.settleIndeterminateSend(reservation: reservation)

        let probe = await authority.probeSend(lease: lease, idempotencyKey: "k1", messageDigest: "d1")
        XCTAssertEqual(probe, .indeterminate)
    }

    func testManualRevocationRaceAroundTheSendCommitFence() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        // Revoke-before-commit: the reservation is cancelled and nothing may mutate the target.
        let losing = await authority.beginSend(lease: lease, idempotencyKey: "loser", messageDigest: "d")
        guard case let .reserved(losingReservation) = losing else { return XCTFail("expected reservation") }
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let losingCommit = await authority.commitSendAuthorization(
            reservation: losingReservation,
            linkGeneration: losingReservation.linkGeneration
        )
        XCTAssertEqual(losingCommit, .linkRevoked)

        // Commit-before-revoke: the already-authorized send still settles exactly once.
        let second = try await activateLink(authority, observer: observer, target: target)
        let secondLease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let winning = await authority.beginSend(lease: secondLease, idempotencyKey: "winner", messageDigest: "d")
        guard case let .reserved(winningReservation) = winning else { return XCTFail("expected reservation") }
        let winningCommit = await authority.commitSendAuthorization(
            reservation: winningReservation,
            linkGeneration: winningReservation.linkGeneration
        )
        XCTAssertEqual(winningCommit, .committed)
        _ = await authority.revoke(linkID: second.id, generation: second.generation, reason: .userRequested)
        await authority.completeSend(
            reservation: winningReservation,
            receipt: DomainAgentSessionLinkSendReceipt(
                targetSessionID: target.sessionID,
                targetItemID: "item-2",
                acceptedAt: Date(timeIntervalSince1970: 43),
                deliveryState: .persisted,
                resultingRunState: "idle"
            )
        )
        let snapshot = await authority.snapshot()
        XCTAssertEqual(snapshot.inFlightSendCount, 0)
        XCTAssertEqual(
            snapshot.retainedSendOutcomeCount,
            0,
            "revocation releases the dead generation's ledger entries"
        )
    }

    func testDeliveryLedgerRejectsOverflowInsteadOfEvictingInFlightWork() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorSend,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()

        var reservations: [DomainAgentSessionLinkSendReservation] = []
        for index in 0 ..< DomainAgentSessionLinkAuthority.inFlightSendLimit {
            let disposition = await authority.beginSend(
                lease: lease,
                idempotencyKey: "key-\(index)",
                messageDigest: "digest-\(index)"
            )
            guard case let .reserved(reservation) = disposition else {
                return XCTFail("expected reservation \(index)")
            }
            reservations.append(reservation)
        }
        let overflow = await authority.beginSend(
            lease: lease,
            idempotencyKey: "overflow",
            messageDigest: "d"
        )
        XCTAssertEqual(overflow, .inFlightLimitReached)
        let inFlight = await authority.snapshot().inFlightSendCount
        XCTAssertEqual(inFlight, DomainAgentSessionLinkAuthority.inFlightSendLimit)

        // Abandoning a failed attempt frees the slot without retaining a phantom receipt.
        await authority.abandonSend(reservation: reservations[0])
        let retry = await authority.beginSend(lease: lease, idempotencyKey: "key-0", messageDigest: "digest-0")
        guard case .reserved = retry else { return XCTFail("expected the freed slot to be reusable") }
    }

    // MARK: - Two-phase shutdown

    func testBeginDrainResumesParkedWaitsAndRejectsNewWorkBeforeHostDrain() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target, status: .running)
        let lease = try await authority.authorize(
            operation: .monitorWait,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let state = try await pollState(authority, observer: observer, target: target)

        async let pending = authority.wait(
            requests: [DomainAgentSessionLinkWaitRequest(lease: lease, cursor: nil)],
            until: .change,
            timeoutSeconds: 60
        )
        try await waitUntilParked(authority, count: 1)
        await authority.beginDrain()
        let result = await pending
        XCTAssertEqual(result.outcome, .shuttingDown)

        let rejected = await authority.reserveLink(observer: makeEndpoint(windowID: 7), target: target)
        XCTAssertEqual(rejected, .rejected(.shuttingDown))
        let denied = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(denied.failureError, .runtimeShuttingDown)
        let cursorResolution = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        )
        XCTAssertEqual(cursorResolution.failureError, .runtimeShuttingDown)

        // The link survives phase one so an in-flight invocation can still settle.
        let survivingLinks = await authority.snapshot().activeLinkCount
        XCTAssertEqual(survivingLinks, 1)
    }

    func testFinishShutdownClearsStateAndAdvancesRuntimeGeneration() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        try await activateLink(authority, observer: observer, target: target)
        let lease = try await authority.authorize(
            operation: .monitorRead,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        ).get()
        let beforeGeneration = await authority.runtimeGeneration
        let state = try await pollState(authority, observer: observer, target: target)

        await authority.beginDrain()
        await authority.finishShutdown()

        let snapshot = await authority.snapshot()
        XCTAssertTrue(snapshot.isShutDown)
        XCTAssertEqual(snapshot.activeLinkCount, 0)
        XCTAssertEqual(snapshot.observedTargetCount, 0)
        XCTAssertEqual(snapshot.parkedWaiterCount, 0)
        XCTAssertEqual(snapshot.readCursorCount, 0)
        XCTAssertGreaterThan(snapshot.runtimeGeneration, beforeGeneration)
        let leaseError = await authority.validate(lease: lease)
        XCTAssertEqual(leaseError, .runtimeShuttingDown)
        let cursorResolution = await authority.resolveWaitCursorTargets(
            observerEndpoint: observer, cursors: [state.waitCursor]
        )
        XCTAssertEqual(cursorResolution.failureError, .runtimeShuttingDown)
        await authority.finishShutdown()
        let generationAfterRepeat = await authority.snapshot().runtimeGeneration
        XCTAssertEqual(generationAfterRepeat, snapshot.runtimeGeneration)
    }

    func testChangeFeedCarriesIdentityAndRevisionsOnly() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        let target = makeEndpoint(windowID: 2)
        var iterator = await authority.changeEvents().makeAsyncIterator()

        let grant = try await activateLink(authority, observer: observer, target: target)
        let activated = await iterator.next()
        XCTAssertEqual(activated?.kind, .activated)
        XCTAssertEqual(activated?.linkID, grant.id)
        XCTAssertEqual(activated?.observerSessionID, observer.sessionID)
        XCTAssertEqual(activated?.observerLinkSetRevision, 1)

        _ = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 2
        )
        let statusChange = await iterator.next()
        XCTAssertEqual(statusChange?.kind, .targetStateChanged)
        XCTAssertNil(
            statusChange?.observerLinkSetRevision,
            "status refreshes must never advance the observer link-set revision"
        )
        let linkSetRevision = await authority.observerLinkSetRevision(observer.sessionID)
        XCTAssertEqual(
            linkSetRevision,
            1,
            "only membership changes bump the prompt-injection revision"
        )

        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let revoked = await iterator.next()
        XCTAssertEqual(revoked?.kind, .revoked)
        XCTAssertEqual(revoked?.observerLinkSetRevision, 2)
    }

    func testRecentRevocationNoticesAreBoundedPerEndpoint() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        for index in 0 ..< (DomainAgentSessionLinkAuthority.recentRevocationNoticesPerEndpoint + 3) {
            let target = makeEndpoint(windowID: 100 + index)
            let grant = try await activateLink(authority, observer: observer, target: target)
            _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .tabClosed)
        }
        let notices = await authority.recentRevocationNotices(forEndpoint: observer)
        XCTAssertEqual(notices.count, DomainAgentSessionLinkAuthority.recentRevocationNoticesPerEndpoint)
    }

    /// Notices belong to the incarnation that held the grant, not to its session UUID.
    ///
    /// A second live incarnation of one session UUID was granted nothing, so handing it the granted
    /// incarnation's endings would leak that a link it never had existed at all.
    func testRecentRevocationNoticesAreScopedToTheExactIncarnation() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint()
        // Same session UUID, different live window: the duplicate incarnation the resolver refuses.
        let duplicate = DomainAgentSessionLinkEndpointIdentity(
            windowID: observer.windowID + 1,
            workspaceID: observer.workspaceID,
            tabID: UUID(),
            sessionID: observer.sessionID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: observer.bindingTransitionGeneration
        )
        let target = makeEndpoint(windowID: 900)
        let grant = try await activateLink(authority, observer: observer, target: target)
        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .tabClosed)

        let granted = await authority.recentRevocationNotices(forEndpoint: observer)
        let ungranted = await authority.recentRevocationNotices(forEndpoint: duplicate)
        XCTAssertEqual(granted.count, 1, "the granted incarnation keeps its own ending")
        XCTAssertTrue(ungranted.isEmpty, "a duplicate incarnation was granted nothing and learns nothing")

        // The target end is likewise addressed by incarnation, and dismissal is too.
        let targetNotices = await authority.recentRevocationNotices(forEndpoint: target)
        XCTAssertEqual(targetNotices.count, 1)
        await authority.clearRecentRevocationNotices(forEndpoint: observer)
        let dismissed = await authority.recentRevocationNotices(forEndpoint: observer)
        let survivingPeerNotices = await authority.recentRevocationNotices(forEndpoint: target)
        XCTAssertTrue(dismissed.isEmpty)
        XCTAssertEqual(
            survivingPeerNotices.count,
            1,
            "dismissing one endpoint's notices must not clear the peer's"
        )
    }

    /// Endpoint-keyed notices must not grow a bucket per dead incarnation forever.
    func testRecentRevocationNoticeEndpointsAreBounded() async throws {
        let authority = makeAuthority()
        let limit = DomainAgentSessionLinkAuthority.recentRevocationNoticeEndpointLimit
        var observers: [DomainAgentSessionLinkEndpointIdentity] = []
        // Each link contributes two endpoint buckets, so this comfortably exceeds the bound.
        for index in 0 ..< limit {
            let observer = makeEndpoint(windowID: 1000 + index)
            let target = makeEndpoint(windowID: 5000 + index)
            observers.append(observer)
            let grant = try await activateLink(authority, observer: observer, target: target)
            _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .tabClosed)
        }
        let oldest = try XCTUnwrap(observers.first)
        let newest = try XCTUnwrap(observers.last)
        let oldestNotices = await authority.recentRevocationNotices(forEndpoint: oldest)
        let newestNotices = await authority.recentRevocationNotices(forEndpoint: newest)
        XCTAssertTrue(
            oldestNotices.isEmpty,
            "the oldest-written endpoint bucket is evicted once the bound is exceeded"
        )
        XCTAssertEqual(
            newestNotices.count,
            1,
            "the most recent endings survive eviction"
        )
    }

    // MARK: - Agent-facing value budgets

    func testAgentFacingTextIsNormalizedAndByteBounded() throws {
        let long = String(repeating: "é", count: 400)
        let snapshot = DomainAgentSessionObservationSnapshot(
            sessionID: UUID(),
            displayName: "Build\n\tAPI   session \(long)",
            providerDisplayName: "Codex",
            status: .running,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: long,
            visibleRowCount: -4,
            lastActivityAt: Date(timeIntervalSince1970: 0)
        )
        let name = try XCTUnwrap(snapshot.displayName)
        XCTAssertLessThanOrEqual(name.utf8.count, DomainAgentSessionLinkTextBudget.displayNameMaxBytes)
        XCTAssertFalse(name.contains("\n"))
        XCTAssertFalse(name.contains("  "))
        XCTAssertLessThanOrEqual(
            snapshot.latestVisibleAssistantPreview?.utf8.count ?? .max,
            DomainAgentSessionLinkTextBudget.assistantPreviewMaxBytes
        )
        XCTAssertEqual(snapshot.visibleRowCount, 0)
        XCTAssertFalse(snapshot.idleForSend, "a running target can never be admitted for send")

        let waitingOn = try XCTUnwrap(DomainAgentSessionWaitingOn(
            summary: "  dependency\n" + String(repeating: "é", count: 300),
            declaredAt: Date(timeIntervalSince1970: 42)
        ))
        XCTAssertLessThanOrEqual(
            waitingOn.summary.utf8.count,
            DomainAgentSessionLinkTextBudget.waitingOnSummaryMaxBytes
        )
        XCTAssertFalse(waitingOn.summary.contains("\n"))
        XCTAssertEqual(waitingOn.declaredAt, Date(timeIntervalSince1970: 42))
        XCTAssertNil(DomainAgentSessionWaitingOn(summary: " \n ", declaredAt: Date()))
    }

    func testPendingInteractionForcesNonIdleSendAdmission() {
        let snapshot = DomainAgentSessionObservationSnapshot(
            sessionID: UUID(),
            displayName: "Planning",
            providerDisplayName: nil,
            status: .idle,
            board: .empty,
            idleForSend: true,
            pendingInteractionKind: .approval,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 1,
            lastActivityAt: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(snapshot.hasPendingInteraction)
        XCTAssertFalse(snapshot.idleForSend)
    }
}

private final class LinkTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private extension Result where Failure == DomainAgentSessionLinkError {
    var failureError: DomainAgentSessionLinkError? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

private extension Result
    where Failure == DomainAgentSessionLinkAuthority.RequestAttentionAuthorizationError
{
    var requestAttentionFailure: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}

extension DomainAgentSessionLinkAuthorityTests {
    func testW0dAtomicPrivateEnvelopeSeedsJoinsAndRejectsStaleWithoutChangingPublicCursor() async throws {
        let authority = makeAuthority()
        let target = makeEndpoint(windowID: 2)
        let first = makeEndpoint()
        let second = makeEndpoint(windowID: 3)
        let initial = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 8, ordinaryThrough: 8))
        guard case let .reserved(reservation, _) = await authority.reserveLink(observer: first, target: target) else { return XCTFail("reservation") }
        guard case .activated = await authority.activateLink(reservation: reservation, initialSnapshot: makeSnapshot(sessionID: target.sessionID), sourcePublicationSequence: 10, runFacts: initial) else { return XCTFail("activation") }
        let seededValue = await authority.observationSnapshot(forTargetEndpoint: target)
        let seeded = try XCTUnwrap(seededValue)
        XCTAssertEqual(seeded.runFacts, initial)
        XCTAssertEqual(seeded.endpoint, target)
        XCTAssertEqual(seeded.sourcePublicationSequence, 10)
        XCTAssertEqual(seeded.snapshot.idleSince, Date(timeIntervalSince1970: 1000), "authority canonicalization and producer facts are one pair")
        let before = try await pollState(authority, observer: first, target: target)
        guard case let .reserved(joining, _) = await authority.reserveLink(observer: second, target: target) else { return XCTFail("join reservation") }
        guard case .activated = await authority.activateLink(reservation: joining, initialSnapshot: makeSnapshot(sessionID: target.sessionID, status: .running), sourcePublicationSequence: 999, runFacts: nil) else { return XCTFail("join activation") }
        let joined = await authority.observationSnapshot(forTargetEndpoint: target)
        XCTAssertEqual(joined?.sourcePublicationSequence, 10)
        XCTAssertEqual(joined?.snapshot, seeded.snapshot)
        XCTAssertEqual(joined?.runFacts, initial, "a joining grant cannot overwrite the installing producer")
        let unknown = await authority.publishTargetSnapshot(endpoint: target, snapshot: makeSnapshot(sessionID: target.sessionID), sourcePublicationSequence: 11, runFacts: nil)
        guard case .unchanged = unknown else { return XCTFail("private nil must not create a public change") }
        let cleared = await authority.observationSnapshot(forTargetEndpoint: target)
        XCTAssertEqual(cleared?.sourcePublicationSequence, 11)
        XCTAssertNil(cleared?.runFacts)
        let stale = await authority.publishTargetSnapshot(endpoint: target, snapshot: makeSnapshot(sessionID: target.sessionID, status: .running), sourcePublicationSequence: 10, runFacts: initial)
        guard case .stale = stale else { return XCTFail("stale pair accepted") }
        let after = try await pollState(authority, observer: first, target: target)
        XCTAssertEqual(after.changeSequence, before.changeSequence)
        let stillCleared = await authority.observationSnapshot(forTargetEndpoint: target)
        XCTAssertEqual(stillCleared?.sourcePublicationSequence, 11)
        XCTAssertNil(stillCleared?.runFacts)
        let foreign = makeEndpoint(windowID: 2, sessionID: target.sessionID)
        let rejected = await authority.observationSnapshot(forTargetEndpoint: foreign)
        XCTAssertNil(rejected, "no partial envelope for an obsolete endpoint")
        let running = await authority.publishTargetSnapshot(endpoint: target, snapshot: makeSnapshot(sessionID: target.sessionID, status: .running), sourcePublicationSequence: 12, runFacts: initial)
        guard case .accepted = running else { return XCTFail("opening") }
        let opening = await authority.observationSnapshot(forTargetEndpoint: target)
        XCTAssertEqual(opening?.snapshot.status, .running)
        XCTAssertEqual(opening?.runFacts, initial)
        let quiet = try XCTUnwrap(AgentRunQuietFacts(settledThrough: 9, ordinaryThrough: 8))
        _ = await authority.publishTargetSnapshot(endpoint: target, snapshot: makeSnapshot(sessionID: target.sessionID), sourcePublicationSequence: 13, runFacts: quiet)
        let closing = await authority.observationSnapshot(forTargetEndpoint: target)
        XCTAssertEqual(closing?.snapshot.status, .idle)
        XCTAssertEqual(closing?.runFacts, quiet)
    }

    func testHandoffProofDeduplicatesSharedGrantFenceAndRejectsRevokedMembershipOrRead() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint(windowID: 1)
        let target = makeEndpoint(windowID: 2)
        _ = await authority.updateCommunicationEligibility([observer.sessionID: observer, target.sessionID: target])
        let grant = try await activateLink(authority, observer: observer, target: target)
        let ref = grant.reference

        // Gather message proof, membership proof, Manage proof, and Read proof all sharing the SAME grant fence.
        let rawPage = await authority.communicationPage(for: observer)
        let commPage = try XCTUnwrap(rawPage)
        XCTAssertEqual(commPage.eligiblePeerCount, 1)
        let rawMessageProof = await authority.communicationProof(
            forReference: ref, direction: .recipient, sender: target, recipient: observer
        )
        let messageProof = try XCTUnwrap(rawMessageProof)
        let rawMembershipProof = await authority.membershipProof(
            for: observer, communicationRevision: commPage.communicationRevision, renderedPeerSessionIDs: [target.sessionID]
        )
        let membershipProof = try XCTUnwrap(rawMembershipProof)
        let rawManaged = await authority.managedObservationAuthorizations(
            observer: observer, requirements: [.init(reference: ref, target: target)]
        )
        let managed = try XCTUnwrap(rawManaged)
        let rawReadAuths = await authority.readDisclosureAuthorizations([
            .init(observer: observer, target: target, reference: ref)
        ])
        let readAuths = try XCTUnwrap(rawReadAuths)

        // Revalidating all proofs simultaneously must acquire the shared grant fence once (no deadlock).
        let combinedResult = try DomainAgentSessionLinkHandoffProof.withValidatedProofs(
            message: .communication(messageProof),
            membership: membershipProof,
            commitAuthorizations: managed + readAuths
        ) {
            "released"
        }
        XCTAssertEqual(combinedResult, "released")

        // Synchronous readiness loss vetoes both message and membership proofs immediately.
        let lossSample = authority.communicationReadiness.sample([target.sessionID: nil])
        XCTAssertThrowsError(try DomainAgentSessionLinkHandoffProof.withValidatedProofs(
            message: .communication(messageProof),
            membership: membershipProof
        ) { "should-fail" })
        _ = await authority.applyCommunicationReadiness(lossSample)

        // Revoking the grant vetoes Manage and Read commit authorizations too.
        _ = await authority.revoke(linkID: ref.linkID, generation: ref.generation, reason: .userRequested)
        XCTAssertThrowsError(try DomainAgentSessionLinkHandoffProof.withValidatedProofs(
            commitAuthorizations: managed + readAuths
        ) { "should-fail" })
    }

    func testNormalizedDisplayNameStripsBidiOverridesAndControlsWithin120Bytes() {
        let hostile = "Alice\u{202E}boB\u{2066}\u{200F}\u{061C}\u{0007}\t  Test\r\nName"
        let normalized = DomainAgentSessionLinkTextBudget.normalized(
            hostile,
            maxBytes: DomainAgentSessionLinkTextBudget.displayNameMaxBytes
        )
        XCTAssertEqual(normalized, "AliceboB Test Name")
        XCTAssertFalse(normalized?.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x2066 || $0.value == 0x200F } == true)
    }

    func testAuthorityDerivesTruthfulToolSurfaceAcrossLinkLevels() async throws {
        let authority = makeAuthority()
        let a = makeEndpoint(windowID: 1)
        let b = makeEndpoint(windowID: 2)
        _ = await authority.updateCommunicationEligibility([a.sessionID: a, b.sessionID: b])

        // Messages-only pair -> peerOnly on both sides.
        let rawInitial = await authority.pairState(between: a, and: b)
        let initialState = try XCTUnwrap(rawInitial)
        let messagesRes = try await authority.reservePairEdit(expected: initialState, edit: .confirm(first: .messages, second: .messages))
        _ = try await authority.commitPairEdit(messagesRes)
        let surfaceAMsg = await authority.agentSessionLinkToolSurface(for: a)
        let surfaceBMsg = await authority.agentSessionLinkToolSurface(for: b)
        XCTAssertEqual(surfaceAMsg, .peerOnly)
        XCTAssertEqual(surfaceBMsg, .peerOnly)

        // A Observe B, B Messages A -> A gets outboundObserve + peerCommunication; B gets inboundObservation + peerCommunication (no laneCreation!).
        let rawState2 = await authority.pairState(between: a, and: b)
        let state2 = try XCTUnwrap(rawState2)
        let obsRes = try await authority.reservePairEdit(expected: state2, edit: .confirm(first: .observe, second: .messages))
        let obsSeed = DomainAgentSessionLinkObservationSeed(endpoint: b, snapshot: makeSnapshot(sessionID: b.sessionID), sourcePublicationSequence: 1)
        _ = try await authority.commitPairEdit(obsRes, seeds: [obsRes.additions[0].linkID: obsSeed])
        let rawSurfaceAObs = await authority.agentSessionLinkToolSurface(for: a)
        let rawSurfaceBObs = await authority.agentSessionLinkToolSurface(for: b)
        let surfaceAObs = try XCTUnwrap(rawSurfaceAObs)
        let surfaceBObs = try XCTUnwrap(rawSurfaceBObs)
        XCTAssertEqual(surfaceAObs, .init(routes: [.outboundObserve, .peerCommunication]))
        XCTAssertEqual(surfaceBObs, .init(routes: [.inboundObservation, .peerCommunication]))
        XCTAssertFalse(surfaceAObs.offeredOperations.contains("create_lane"))
        XCTAssertFalse(surfaceBObs.offeredOperations.contains("create_lane"))
    }

    func testRestrictedOutboundGrantExcludesPeerSurfaceFromCatalogUntilStandardPairExists() async throws {
        let authority = makeAuthority()
        let observer = makeEndpoint(windowID: 1)
        let restrictedTarget = makeEndpoint(windowID: 2)
        let standardPeer = makeEndpoint(windowID: 3)
        _ = await authority.updateCommunicationEligibility([
            observer.sessionID: observer,
            restrictedTarget.sessionID: restrictedTarget,
            standardPeer.sessionID: standardPeer
        ])

        // Activate a restricted `.version1` outbound grant (level == nil).
        _ = try await activateLink(
            authority,
            observer: observer,
            target: restrictedTarget,
            capabilities: DomainAgentSessionLinkCapability.version1
        )
        let rawRestrictedSurface = await authority.agentSessionLinkToolSurface(for: observer)
        let restrictedSurface = try XCTUnwrap(rawRestrictedSurface)
        XCTAssertEqual(restrictedSurface, .init(routes: [.outboundRestricted]))
        XCTAssertFalse(restrictedSurface.offeredOperations.contains("message"))

        // Adding a separate standard Messages pair adds `.peerCommunication` truthfully.
        let rawState = await authority.pairState(between: observer, and: standardPeer)
        let state = try XCTUnwrap(rawState)
        let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
        _ = try await authority.commitPairEdit(res)
        let rawCombinedSurface = await authority.agentSessionLinkToolSurface(for: observer)
        let combinedSurface = try XCTUnwrap(rawCombinedSurface)
        XCTAssertEqual(combinedSurface, .init(routes: [.outboundRestricted, .peerCommunication]))
        XCTAssertTrue(combinedSurface.offeredOperations.contains("message"))
    }

    func testCoalescedTransientLossAndRecoveryRejectsOldMembershipGenerationWhilePreservingUnrelatedPair() async throws {
        let authority = makeAuthority()
        let recipient = makeEndpoint(windowID: 1)
        let sender = makeEndpoint(windowID: 2)
        let unrelated = makeEndpoint(windowID: 3)
        _ = await authority.updateCommunicationEligibility([
            recipient.sessionID: recipient,
            sender.sessionID: sender,
            unrelated.sessionID: unrelated
        ])

        for peer in [sender, unrelated] {
            let rawState = await authority.pairState(between: recipient, and: peer)
            let state = try XCTUnwrap(rawState)
            let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
            _ = try await authority.commitPairEdit(res)
        }

        let rawOldProof = await authority.communicationProof(sender: sender, destinationSessionID: recipient.sessionID)
        let oldProof = try XCTUnwrap(rawOldProof)
        let rawUnrelatedProof = await authority.communicationProof(sender: unrelated, destinationSessionID: recipient.sessionID)
        let unrelatedProof = try XCTUnwrap(rawUnrelatedProof)

        // Rapid coalesced eligibility loss + recovery on `sender` while the underlying grant reference survives.
        _ = authority.communicationReadiness.sample([sender.sessionID: nil])
        let recoverySample = authority.communicationReadiness.sample([sender.sessionID: sender])
        _ = await authority.applyCommunicationReadiness(recoverySample)

        // Old queued proof with the original membershipGeneration must be rejected!
        let replayedOld = await authority.communicationProof(
            forReference: oldProof.reference,
            direction: oldProof.direction,
            membershipGeneration: oldProof.membershipGeneration,
            sender: sender,
            recipient: recipient
        )
        XCTAssertNil(replayedOld, "transient loss + recovery must advance pair membership generation and reject old queued text")
        XCTAssertThrowsError(try oldProof.withLiveProof { "stale" })

        // Fresh post-recovery proof acquires the new membershipGeneration and succeeds.
        let rawFreshProof = await authority.communicationProof(sender: sender, destinationSessionID: recipient.sessionID)
        let freshProof = try XCTUnwrap(rawFreshProof)
        XCTAssertEqual(freshProof.reference, oldProof.reference, "grant reference survived transient loss")
        XCTAssertGreaterThan(freshProof.membershipGeneration, oldProof.membershipGeneration)
        XCTAssertEqual(try freshProof.withLiveProof { "fresh" }, "fresh")

        // Unrelated pair's membership generation and live proof remain untouched.
        let replayedUnrelated = await authority.communicationProof(
            forReference: unrelatedProof.reference,
            direction: unrelatedProof.direction,
            membershipGeneration: unrelatedProof.membershipGeneration,
            sender: unrelated,
            recipient: recipient
        )
        XCTAssertEqual(replayedUnrelated?.membershipGeneration, unrelatedProof.membershipGeneration)
        XCTAssertEqual(try unrelatedProof.withLiveProof { "unrelated" }, "unrelated")
    }

    func testPeerPageProofAndDualRevisionMembershipProofCatchOffPrefixRevocationScopeExpiryAndZeroRow() async throws {
        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1000)
            func now() -> Date {
                lock.withLock { value }
            }

            func set(_ next: Date) {
                lock.withLock { value = next }
            }
        }
        let clock = TestClock()
        let authority = makeAuthority(now: { clock.now() })
        let consent = DomainDelegationScopeLinkConsent()
        let installedConsent = await authority.installScopeConsent(consent)
        XCTAssertTrue(installedConsent)

        let caller = makeEndpoint(windowID: 1)
        let peer1 = makeEndpoint(windowID: 2)
        let peer2 = makeEndpoint(windowID: 3)
        let scopeID = UUID()
        let baseDate = clock.now()
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: caller.sessionID,
                kind: .session(targetSessionID: peer2.sessionID),
                capabilities: DomainDelegationScopeCapability.allSessionsPermitted.union([.control]),
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(60)),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = await authority.updateCommunicationEligibility([
            caller.sessionID: caller,
            peer1.sessionID: peer1,
            peer2.sessionID: peer2
        ])

        // Two outbound Manage links (one user-owned, one scoped off-prefix).
        let grant1 = try await activateLink(authority, observer: caller, target: peer1)
        let grant2 = try await activateLink(authority, observer: caller, target: peer2, sourceScopeID: scopeID)

        // 1. Page proof with limit=1 (only peer1 on page, scoped peer2 off-page).
        let rawPageWithProof = await authority.communicationPageWithProof(for: caller, offset: 0, limit: 1)
        let pageWithProof = try XCTUnwrap(rawPageWithProof)
        XCTAssertEqual(pageWithProof.page.eligiblePeerCount, 2)
        XCTAssertEqual(try pageWithProof.proof.withValidatedPage { "ok" }, "ok")

        // Zero-row active inventory membership proof fencing BOTH revisions.
        let outboundRev = await authority.observerLinkSetRevision(caller.sessionID)
        let rawZeroRowProof = await authority.membershipProof(
            for: caller,
            outboundLinkSetRevision: outboundRev,
            communicationRevision: pageWithProof.page.communicationRevision,
            requiresOutbound: true,
            requiresConnections: true,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        let zeroRowProof = try XCTUnwrap(rawZeroRowProof)
        XCTAssertEqual(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: zeroRowProof) { "zero-row-ok" },
            "zero-row-ok"
        )

        // Off-page scope expiry synchronously vetoes BOTH page proof AND zero-row membership proof!
        clock.set(baseDate.addingTimeInterval(120))
        XCTAssertThrowsError(try pageWithProof.proof.withValidatedPage { "expired" })
        XCTAssertThrowsError(try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: zeroRowProof) { "expired" })

        // Reset clock, refresh consent, verify off-prefix outbound grant revocation vetoes dual-revision membership proof.
        clock.set(baseDate)
        _ = await authority.refreshCommunicationConsent()
        let outboundRev2 = await authority.observerLinkSetRevision(caller.sessionID)
        let commRev2 = await authority.communicationRevision(for: caller)
        let rawPrefixOnlyProof = await authority.membershipProof(
            for: caller,
            outboundLinkSetRevision: outboundRev2,
            communicationRevision: commRev2,
            requiresOutbound: true,
            requiresConnections: true,
            renderedPeerSessionIDs: [peer1.sessionID],
            renderedOutboundReferences: [grant1.reference]
        )
        let prefixOnlyProof = try XCTUnwrap(rawPrefixOnlyProof)
        XCTAssertEqual(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: prefixOnlyProof) { "prefix-ok" },
            "prefix-ok"
        )

        // Revoke off-prefix grant2 -> dual-revision check synchronously vetoes prefixOnlyProof!
        _ = await authority.revoke(linkID: grant2.id, generation: grant2.generation, reason: .userRequested)
        XCTAssertThrowsError(try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: prefixOnlyProof) { "stale" })
    }

    func testBoundedWorkAt73PeersAndTenThousandUnrelatedPairs() async throws {
        let authority = makeAuthority()
        let hub = makeEndpoint(windowID: 1)
        var hubPeers: [DomainAgentSessionLinkEndpointIdentity] = []
        hubPeers.reserveCapacity(73)
        var eligibility: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [hub.sessionID: hub]
        for index in 0 ..< 73 {
            let peer = makeEndpoint(windowID: (index % 4) + 2)
            hubPeers.append(peer)
            eligibility[peer.sessionID] = peer
        }
        _ = await authority.updateCommunicationEligibility(eligibility)
        for peer in hubPeers {
            let rawState = await authority.pairState(between: hub, and: peer)
            let state = try XCTUnwrap(rawState)
            let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
            _ = try await authority.commitPairEdit(res)
        }

        // Add 10,000 unrelated Messages pairs.
        var unrelatedEligibility: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [:]
        var unrelatedPairs: [(DomainAgentSessionLinkEndpointIdentity, DomainAgentSessionLinkEndpointIdentity)] = []
        unrelatedPairs.reserveCapacity(10000)
        for index in 0 ..< 10000 {
            let left = makeEndpoint(windowID: 10 + (index % 5))
            let right = makeEndpoint(windowID: 20 + (index % 5))
            unrelatedPairs.append((left, right))
            unrelatedEligibility[left.sessionID] = left
            unrelatedEligibility[right.sessionID] = right
        }
        _ = await authority.updateCommunicationEligibility(unrelatedEligibility)
        for (left, right) in unrelatedPairs {
            let rawState = await authority.pairState(between: left, and: right)
            let state = try XCTUnwrap(rawState)
            let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
            _ = try await authority.commitPairEdit(res)
        }

        // 1. communicationSnapshot(limit: 0) must do ZERO peer scans!
        let beforeZero = await authority.test_communicationPeerScanVisits
        let zeroSnap = await authority.communicationSnapshot(for: hub, limit: 0, trackedPeerEndpoints: [])
        let afterZero = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(zeroSnap.page?.eligiblePeerCount, 73)
        XCTAssertEqual(afterZero - beforeZero, 0, "limit == 0 with no tracked peers must not walk hub neighbors")

        // 2. communicationProof must do ZERO peer scans!
        let sortedHubPeers = hubPeers.sorted { $0.sessionID.uuidString < $1.sessionID.uuidString }
        let targetPeer = sortedHubPeers[50]
        let beforeProof = await authority.test_communicationPeerScanVisits
        let proof = await authority.communicationProof(sender: targetPeer, destinationSessionID: hub.sessionID)
        let afterProof = await authority.test_communicationPeerScanVisits
        XCTAssertNotNil(proof)
        XCTAssertEqual(afterProof - beforeProof, 0, "communicationProof must be O(1) without walking hub neighbors")

        // 3. Bounded prompt snapshot (limit: 12 + 1 tracked peer) must touch <= 13 entries, never 73 or 10,000!
        let beforePrompt = await authority.test_communicationPeerScanVisits
        let promptSnap = await authority.communicationSnapshot(for: hub, limit: 12, trackedPeerEndpoints: [targetPeer])
        let afterPrompt = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(promptSnap.page?.items.count, 12)
        XCTAssertEqual(promptSnap.peers.count, 1)
        XCTAssertLessThanOrEqual(afterPrompt - beforePrompt, 13, "bounded prompt snapshot must not enumerate all 73 peers")

        // 3b. Non-empty `excludingReferences` (one off-page excluded grant on the 73-neighbor hub!)
        //     must STILL keep zero-limit snapshots & proofs at 0 hub scans and 12-row discovery
        //     strictly bounded to <= offset + limit + |excluded| (NEVER scanning all 73 peers!).
        let offPagePeer = try XCTUnwrap(sortedHubPeers.last)
        let onPagePeer = try XCTUnwrap(sortedHubPeers.first)
        let rawOffPageProof = await authority.communicationProof(sender: hub, destinationSessionID: offPagePeer.sessionID)
        let offPageProof = try XCTUnwrap(rawOffPageProof)
        let rawOnPageProof = await authority.communicationProof(sender: hub, destinationSessionID: onPagePeer.sessionID)
        let onPageProof = try XCTUnwrap(rawOnPageProof)
        let offPageExcluded: Set<DomainAgentSessionLinkReference> = [offPageProof.reference]
        let onPageExcluded: Set<DomainAgentSessionLinkReference> = [onPageProof.reference]

        let beforeZeroExcl = await authority.test_communicationPeerScanVisits
        let zeroSnapExcl = await authority.communicationSnapshot(
            for: hub,
            limit: 0,
            trackedPeerEndpoints: [],
            excludingReferences: offPageExcluded
        )
        let afterZeroExcl = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(zeroSnapExcl.page?.eligiblePeerCount, 72)
        XCTAssertEqual(afterZeroExcl - beforeZeroExcl, 0, "limit == 0 with non-empty excludingReferences must do 0 hub scans")

        let beforeProofExcl = await authority.test_communicationPeerScanVisits
        let validProofWithExcl = await authority.communicationProof(
            sender: targetPeer,
            destinationSessionID: hub.sessionID,
            excludingReferences: offPageExcluded
        )
        let unwrappedValidProof = try XCTUnwrap(validProofWithExcl)
        let reproofWithExcl = await authority.communicationProof(
            forReference: unwrappedValidProof.reference,
            direction: unwrappedValidProof.direction,
            membershipGeneration: unwrappedValidProof.membershipGeneration,
            sender: targetPeer,
            recipient: hub,
            excludingReferences: offPageExcluded
        )
        let afterProofExcl = await authority.test_communicationPeerScanVisits
        XCTAssertNotNil(reproofWithExcl)
        XCTAssertEqual(afterProofExcl - beforeProofExcl, 0, "communicationProof and reproof with unrelated excluded refs must do 0 hub scans")

        let beforePageOffExcl = await authority.test_communicationPeerScanVisits
        let pageOffExcl = await authority.communicationPage(
            for: hub,
            offset: 0,
            limit: 12,
            excludingReferences: offPageExcluded
        )
        let afterPageOffExcl = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(pageOffExcl?.eligiblePeerCount, 72)
        XCTAssertEqual(pageOffExcl?.items.count, 12)
        XCTAssertLessThanOrEqual(
            afterPageOffExcl - beforePageOffExcl,
            13,
            "12-row page with 1 off-page excluded ref must stay <= offset + limit + |excluded|, never 73"
        )

        let beforePageOnExcl = await authority.test_communicationPeerScanVisits
        let pageOnExcl = await authority.communicationPage(
            for: hub,
            offset: 0,
            limit: 12,
            excludingReferences: onPageExcluded
        )
        let afterPageOnExcl = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(pageOnExcl?.eligiblePeerCount, 72)
        XCTAssertEqual(pageOnExcl?.items.count, 12)
        XCTAssertFalse(pageOnExcl?.items.contains { $0.endpoint == onPagePeer } ?? true)
        XCTAssertLessThanOrEqual(
            afterPageOnExcl - beforePageOnExcl,
            13,
            "12-row page with 1 on-page excluded ref must stay <= offset + limit + |excluded|, never 73"
        )

        // 3c. Deep-offset excluded pagination (offset = 60, limit = 12 with 1 excluded peer at index 0)
        //     must seek directly past offset using excluded positions (<= 13 visits, never 73)!
        let beforeDeepPage = await authority.test_communicationPeerScanVisits
        let deepPage = await authority.communicationPage(
            for: hub,
            offset: 60,
            limit: 12,
            excludingReferences: onPageExcluded
        )
        let afterDeepPage = await authority.test_communicationPeerScanVisits
        XCTAssertEqual(deepPage?.eligiblePeerCount, 72)
        XCTAssertEqual(deepPage?.items.count, 12)
        XCTAssertEqual(
            deepPage?.items.map(\.endpoint),
            Array(sortedHubPeers.dropFirst(1).dropFirst(60).prefix(12)),
            "deep-offset excluded page must return exact logical slice after seeking past excluded index"
        )
        XCTAssertLessThanOrEqual(
            afterDeepPage - beforeDeepPage,
            13,
            "deep-offset excluded pagination must seek using excluded positions instead of replaying all 60 prefix peers"
        )

        // 3d. Catalog consent ingress on a 73-peer Messages-only hub must do ZERO scope/link scans!
        let ingressBefore = await authority.test_catalogConsentIngressVisits
        let messagesHubExpiry = await authority.catalogConsentExpiresAt(endpoint: hub)
        let ingressAfter = await authority.test_catalogConsentIngressVisits
        XCTAssertNil(messagesHubExpiry)
        XCTAssertEqual(ingressAfter - ingressBefore, 0, "Messages-only 73-peer hub catalog ingress must perform zero scope scans")

        // 4. Sparse presentationSnapshot on one unrelated endpoint must not scan the 10,000 Messages pairs!
        let sparse = makeEndpoint(windowID: 99)
        let beforePres = await authority.test_communicationPeerScanVisits
        let pres = await authority.presentationSnapshot(additionalEndpoints: [sparse])
        let afterPres = await authority.test_communicationPeerScanVisits
        XCTAssertTrue(pres.endpoints.isEmpty)
        XCTAssertEqual(afterPres - beforePres, 0, "unrelated presentationSnapshot must stay O(1) across 10,000 Messages pairs")

        // 5. Partial exclusion on an on-page pair (two directional grants, exclude only one)
        //    preserves the surviving direction's exact yourLevel/peerLevel semantics!
        let partialPeer = sortedHubPeers[1]
        let rawPartialPairState = await authority.pairState(between: hub, and: partialPeer)
        let partialPairState = try XCTUnwrap(rawPartialPairState)
        let partialRes = try await authority.reservePairEdit(
            expected: partialPairState,
            edit: .confirm(first: .observe, second: .manage)
        )
        var partialSeeds: [UUID: DomainAgentSessionLinkObservationSeed] = [:]
        for addition in partialRes.additions where addition.level != .messages {
            partialSeeds[addition.linkID] = DomainAgentSessionLinkObservationSeed(
                endpoint: addition.target,
                snapshot: makeSnapshot(sessionID: addition.target.sessionID),
                sourcePublicationSequence: 1
            )
        }
        let partialCommitted = try await authority.commitPairEdit(partialRes, seeds: partialSeeds)
        let hubToPartialGrant = try XCTUnwrap(
            partialCommitted.activations.map(\.grant).first { $0.observer == hub && $0.target == partialPeer }
        )
        let partialPage = await authority.communicationPage(
            for: hub,
            offset: 0,
            limit: 12,
            excludingReferences: [hubToPartialGrant.reference]
        )
        let partialRow = try XCTUnwrap(partialPage?.items.first { $0.endpoint == partialPeer })
        XCTAssertEqual(partialPage?.eligiblePeerCount, 73, "partially excluded peer remains eligible via surviving direction")
        XCTAssertEqual(partialRow.yourLevel, .messages, "excluding hub->peer observe grant must downgrade yourLevel to .messages")
        XCTAssertEqual(partialRow.peerLevel, .manage, "surviving peer->hub manage grant must keep peerLevel == .manage")
    }

    func testHubObserveTeardownAndConsentRefreshAvoidQuadraticAndUnscopedScans() async throws {
        let baseDate = Date(timeIntervalSince1970: 1000)
        let authority = makeAuthority(now: { baseDate })
        let consent = DomainDelegationScopeLinkConsent()
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)

        // 1. Unscoped 73-link Observe hub: ZERO outbound freshness syncs on insert AND bulk teardown!
        let unscopedHub = makeEndpoint(windowID: 1)
        let unscopedTargets = (0 ..< 73).map { makeEndpoint(windowID: ($0 % 4) + 2) }
        let syncBeforeUnscoped = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeUnscoped = await authority.test_outboundFreshnessScopeVisits
        for target in unscopedTargets {
            _ = try await activateLink(authority, observer: unscopedHub, target: target)
        }
        _ = await authority.invalidateSession(sessionID: unscopedHub.sessionID, reason: .sessionDeleted)
        let syncAfterUnscoped = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterUnscoped = await authority.test_outboundFreshnessScopeVisits
        XCTAssertEqual(syncAfterUnscoped - syncBeforeUnscoped, 0, "unscoped 73-link Observe hub must never invoke syncOutboundFreshness")
        XCTAssertEqual(visitsAfterUnscoped - visitsBeforeUnscoped, 0, "unscoped 73-link Observe hub must do zero scope scans")

        // 2. Scoped 73-link Observe hub (1 shared scope): 1 sync on insert + 1 batched sync on bulk teardown!
        let scopedHubShared = makeEndpoint(windowID: 10)
        let sharedTargets = (0 ..< 73).map { makeEndpoint(windowID: 11 + ($0 % 4)) }
        let sharedScopeID = UUID()
        consent.replace([
            DomainDelegationScopeGrant(
                id: sharedScopeID,
                granteeSessionID: scopedHubShared.sessionID,
                kind: .allSessions,
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(300)),
                origin: .user,
                grantedAt: baseDate,
                unrestricted: true
            )
        ])
        let syncBeforeSharedInsert = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeSharedInsert = await authority.test_outboundFreshnessScopeVisits
        let nonUniqueBeforeSharedInsert = await authority.test_scopedLinkBucketNonUniqueMutations
        for target in sharedTargets {
            _ = try await activateLink(
                authority,
                observer: scopedHubShared,
                target: target,
                capabilities: DomainAgentSessionLinkCapability.version1,
                sourceScopeID: sharedScopeID
            )
        }
        let syncAfterSharedInsert = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterSharedInsert = await authority.test_outboundFreshnessScopeVisits
        let nonUniqueAfterSharedInsert = await authority.test_scopedLinkBucketNonUniqueMutations
        XCTAssertEqual(syncAfterSharedInsert - syncBeforeSharedInsert, 1, "73 links sharing one scope must sync freshness once on insert")
        XCTAssertEqual(visitsAfterSharedInsert - visitsBeforeSharedInsert, 1)
        XCTAssertEqual(
            nonUniqueAfterSharedInsert - nonUniqueBeforeSharedInsert,
            0,
            "73 links sharing one scope must mutate ScopedLinkBucket in place with zero non-unique CoW copies on insert"
        )

        let syncBeforeSharedTeardown = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeSharedTeardown = await authority.test_outboundFreshnessScopeVisits
        let nonUniqueBeforeSharedTeardown = await authority.test_scopedLinkBucketNonUniqueMutations
        _ = await authority.invalidateSession(sessionID: scopedHubShared.sessionID, reason: .sessionDeleted)
        let syncAfterSharedTeardown = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterSharedTeardown = await authority.test_outboundFreshnessScopeVisits
        let nonUniqueAfterSharedTeardown = await authority.test_scopedLinkBucketNonUniqueMutations
        XCTAssertEqual(syncAfterSharedTeardown - syncBeforeSharedTeardown, 1, "bulk teardown must batch freshness sync once per observer")
        XCTAssertEqual(visitsAfterSharedTeardown - visitsBeforeSharedTeardown, 0)
        XCTAssertEqual(
            nonUniqueAfterSharedTeardown - nonUniqueBeforeSharedTeardown,
            0,
            "73-link shared-scope bulk teardown must mutate ScopedLinkBucket in place with zero non-unique CoW copies"
        )

        // 3. Scoped 73-link Observe hub (73 distinct scopes): bulk teardown batches 1 sync with 0 scope visits (never N(N-1)/2 = 2628)!
        let scopedHubDistinct = makeEndpoint(windowID: 20)
        let distinctTargets = (0 ..< 73).map { makeEndpoint(windowID: 21 + ($0 % 4)) }
        var distinctEligibility: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [
            scopedHubDistinct.sessionID: scopedHubDistinct
        ]
        for target in distinctTargets {
            distinctEligibility[target.sessionID] = target
        }
        _ = await authority.updateCommunicationEligibility(distinctEligibility)
        let distinctScopeIDs = distinctTargets.map { _ in UUID() }
        consent.replace(zip(distinctTargets, distinctScopeIDs).map { target, scopeID in
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: scopedHubDistinct.sessionID,
                kind: .session(targetSessionID: target.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(300)),
                origin: .user,
                grantedAt: baseDate,
                unrestricted: true
            )
        })
        let syncBeforeDistinctInsert = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeDistinctInsert = await authority.test_outboundFreshnessScopeVisits
        let commScopedBeforeInsert = await authority.test_communicationScopedFreshnessVisits
        var distinctGrants: [DomainAgentSessionLinkGrant] = []
        for (target, scopeID) in zip(distinctTargets, distinctScopeIDs) {
            let grant = try await activateLink(
                authority,
                observer: scopedHubDistinct,
                target: target,
                capabilities: DomainAgentSessionLinkCapability.version1,
                sourceScopeID: scopeID
            )
            distinctGrants.append(grant)
        }
        let syncAfterDistinctInsert = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterDistinctInsert = await authority.test_outboundFreshnessScopeVisits
        let commScopedAfterInsert = await authority.test_communicationScopedFreshnessVisits
        XCTAssertEqual(
            syncAfterDistinctInsert - syncBeforeDistinctInsert,
            73,
            "73 distinct scoped inserts must perform 1 incremental freshness update each"
        )
        XCTAssertEqual(
            visitsAfterDistinctInsert - visitsBeforeDistinctInsert,
            73,
            "73 distinct scoped inserts must visit 1 scope each (73 total, never N(N+1)/2 = 2701)"
        )
        XCTAssertEqual(
            commScopedAfterInsert - commScopedBeforeInsert,
            0,
            "73 distinct scoped inserts on a communication-eligible hub must update scoped mins in O(1), never scanning all hub pairs twice (5402)"
        )

        // Membership proof AND catalog consent ingress on the 73-distinct-scope hub must both read
        // the incremental cache in O(1) with ZERO scope scans!
        let distinctOutRev = await authority.observerLinkSetRevision(scopedHubDistinct.sessionID)
        let distinctCommRev = await authority.communicationRevision(for: scopedHubDistinct)
        let visitsBeforeProof = await authority.test_outboundFreshnessScopeVisits
        let proofScopeVisitsBefore = await authority.test_membershipProofScopeVisits
        let distinctProof = await authority.membershipProof(
            for: scopedHubDistinct,
            outboundLinkSetRevision: distinctOutRev,
            communicationRevision: distinctCommRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        let visitsAfterProof = await authority.test_outboundFreshnessScopeVisits
        let proofScopeVisitsAfter = await authority.test_membershipProofScopeVisits
        XCTAssertNotNil(distinctProof)
        XCTAssertEqual(visitsAfterProof - visitsBeforeProof, 0, "membershipProof must read cached freshness with 0 scope scans")
        XCTAssertEqual(proofScopeVisitsAfter - proofScopeVisitsBefore, 0, "zero-row proof on 73-scoped hub must take O(1) fast path with 0 scans")

        // Verify `test_membershipProofScopeVisits` genuinely instruments rendered/fallback proof visits!
        let renderedVisitsBefore = await authority.test_membershipProofScopeVisits
        let renderedProof = await authority.membershipProof(
            for: scopedHubDistinct,
            outboundLinkSetRevision: distinctOutRev,
            communicationRevision: distinctCommRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [distinctGrants[0].reference]
        )
        let renderedVisitsAfter = await authority.test_membershipProofScopeVisits
        XCTAssertNotNil(renderedProof)
        XCTAssertEqual(renderedVisitsAfter - renderedVisitsBefore, 1, "rendered scoped outbound ref must visit exactly 1 scope")

        let ingressVisitsBefore = await authority.test_catalogConsentIngressVisits
        let distinctIngressExpiry = await authority.catalogConsentExpiresAt(endpoint: scopedHubDistinct)
        let ingressVisitsAfter = await authority.test_catalogConsentIngressVisits
        XCTAssertEqual(distinctIngressExpiry, baseDate.addingTimeInterval(300))
        XCTAssertEqual(ingressVisitsAfter - ingressVisitsBefore, 0, "catalogConsentExpiresAt must read cached freshness with 0 scans")

        let syncBeforeDistinctTeardown = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeDistinctTeardown = await authority.test_outboundFreshnessScopeVisits
        _ = await authority.invalidateSession(sessionID: scopedHubDistinct.sessionID, reason: .sessionDeleted)
        let syncAfterDistinctTeardown = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterDistinctTeardown = await authority.test_outboundFreshnessScopeVisits
        XCTAssertEqual(syncAfterDistinctTeardown - syncBeforeDistinctTeardown, 1, "bulk teardown of 73 distinct scopes must sync once, not 73 times")
        XCTAssertEqual(visitsAfterDistinctTeardown - visitsBeforeDistinctTeardown, 0, "bulk teardown must avoid O(N^2) scope rebuilding")

        // 4. Consent refresh visits ONLY observers with active scoped observation links (zero visits for 50 unscoped observers!).
        for index in 0 ..< 50 {
            let obs = makeEndpoint(windowID: 30 + (index % 5))
            let tgt = makeEndpoint(windowID: 40 + (index % 5))
            _ = try await activateLink(authority, observer: obs, target: tgt)
        }
        let scopedObsA = makeEndpoint(windowID: 50)
        let scopedTgtA = makeEndpoint(windowID: 51)
        let scopedObsB = makeEndpoint(windowID: 52)
        let scopedTgtB = makeEndpoint(windowID: 53)
        let scopeA = UUID()
        let scopeB = UUID()
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeA,
                granteeSessionID: scopedObsA.sessionID,
                kind: .session(targetSessionID: scopedTgtA.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(300)),
                origin: .user,
                grantedAt: baseDate,
                unrestricted: true
            ),
            DomainDelegationScopeGrant(
                id: scopeB,
                granteeSessionID: scopedObsB.sessionID,
                kind: .session(targetSessionID: scopedTgtB.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(300)),
                origin: .user,
                grantedAt: baseDate,
                unrestricted: true
            )
        ])
        _ = try await activateLink(
            authority,
            observer: scopedObsA,
            target: scopedTgtA,
            capabilities: DomainAgentSessionLinkCapability.version1,
            sourceScopeID: scopeA
        )
        _ = try await activateLink(
            authority,
            observer: scopedObsB,
            target: scopedTgtB,
            capabilities: DomainAgentSessionLinkCapability.version1,
            sourceScopeID: scopeB
        )

        let syncBeforeConsentRefresh = await authority.test_outboundFreshnessSyncCalls
        let visitsBeforeConsentRefresh = await authority.test_outboundFreshnessScopeVisits
        _ = await authority.refreshCommunicationConsent()
        let syncAfterConsentRefresh = await authority.test_outboundFreshnessSyncCalls
        let visitsAfterConsentRefresh = await authority.test_outboundFreshnessScopeVisits
        XCTAssertEqual(
            syncAfterConsentRefresh - syncBeforeConsentRefresh,
            2,
            "refreshCommunicationConsent must visit only the 2 scoped observers, never the 50 unscoped observers"
        )
        XCTAssertEqual(visitsAfterConsentRefresh - visitsBeforeConsentRefresh, 2)
    }

    func testAtomicCatalogSurfaceFailsClosedOnSynchronousReadinessWithdrawalWithoutExpandingToFull() async throws {
        let authority = makeAuthority()
        let caller = makeEndpoint(windowID: 1)
        let peer = makeEndpoint(windowID: 2)
        _ = await authority.updateCommunicationEligibility([caller.sessionID: caller, peer.sessionID: peer])
        let rawState = await authority.pairState(between: caller, and: peer)
        let state = try XCTUnwrap(rawState)
        let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
        _ = try await authority.commitPairEdit(res)

        // While live: atomic snapshot reports peer-only surface, never `.full`.
        let liveSnap = await authority.catalogSurfaceSnapshot(for: caller)
        XCTAssertTrue(liveSnap.hasActiveCommunication)
        XCTAssertTrue(liveSnap.hasAnyActiveLink)
        XCTAssertFalse(liveSnap.hasActiveOutboundLink)
        XCTAssertEqual(liveSnap.derivedSurface, .peerOnly)
        XCTAssertNil(AgentSessionLinkToolSurface(activeRoutes: []), "empty active routes must never expand to .full")

        // Synchronous readiness withdrawal BEFORE authority audit (`communicationRevision` unchanged!):
        // atomic catalog surface MUST fail closed with `derivedSurface == nil`, NEVER promoting to `.full`!
        let revBefore = liveSnap.communicationRevision
        _ = authority.communicationReadiness.sample([peer.sessionID: nil])
        let withdrawnSnap = await authority.catalogSurfaceSnapshot(for: caller)
        XCTAssertEqual(withdrawnSnap.communicationRevision, revBefore, "synchronous readiness loss precedes actor revision bump")
        XCTAssertFalse(withdrawnSnap.hasActiveCommunication)
        XCTAssertFalse(withdrawnSnap.hasAnyActiveLink)
        XCTAssertNil(withdrawnSnap.derivedSurface, "empty routes after readiness loss must return nil, never .full")
        XCTAssertNotEqual(withdrawnSnap, liveSnap, "revalidation must detect synchronous readiness withdrawal")
        let surfaceAfterLoss = await authority.agentSessionLinkToolSurface(for: caller)
        XCTAssertNil(surfaceAfterLoss, "agentSessionLinkToolSurface must return nil on empty active routes, never .full")
    }

    func testOffPageScopedOutboundZeroRowProofFailsClosedAfterExpiryAndConsentRefreshBeforeRemoval() async throws {
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 1000)
            func now() -> Date {
                lock.withLock { value }
            }

            func set(_ next: Date) {
                lock.withLock { value = next }
            }
        }
        let clock = ClockBox()
        let authority = makeAuthority(now: { clock.now() })
        let consent = DomainDelegationScopeLinkConsent()
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)

        let observer = makeEndpoint(windowID: 1)
        // Deliberately leave `ineligibleTarget` communication-ineligible so `observer-ineligibleTarget`
        // is NOT in `communication.scopedPairs` and `refreshCommunicationConsent` does not bump revisions!
        let ineligibleTarget = makeEndpoint(windowID: 2)
        let scopeID = UUID()
        let baseDate = clock.now()
        let expiry = baseDate.addingTimeInterval(60)
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: ineligibleTarget.sessionID),
                capabilities: DomainDelegationScopeCapability.allSessionsPermitted.union([.control]),
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = try await activateLink(authority, observer: observer, target: ineligibleTarget, sourceScopeID: scopeID)

        let outboundRev = await authority.observerLinkSetRevision(observer.sessionID)
        let commRev = await authority.communicationRevision(for: observer)

        // Mint a zero-row outbound membership proof (`renderedOutboundReferences: []`) while live.
        let rawZeroRowProof = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: outboundRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        let zeroRowProof = try XCTUnwrap(rawZeroRowProof)
        XCTAssertEqual(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: zeroRowProof) { "live" },
            "live"
        )

        // Advance past expiry AND run `refreshCommunicationConsent()` BEFORE physical grant removal:
        // outboundLinkSetRevision advances on consent change, so BOTH the old proof AND any proof
        // minted after refresh against the pre-refresh revision fail closed!
        clock.set(expiry.addingTimeInterval(1))
        _ = await authority.refreshCommunicationConsent()
        let outboundRevAfter = await authority.observerLinkSetRevision(observer.sessionID)
        let commRevAfter = await authority.communicationRevision(for: observer)
        XCTAssertGreaterThan(outboundRevAfter, outboundRev, "consent expiry refresh must advance outboundLinkSetRevision")
        XCTAssertEqual(commRevAfter, commRev)
        XCTAssertThrowsError(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: zeroRowProof) { "stale-expired" },
            "expired off-page scoped zero-row proof must fail closed even after refreshCommunicationConsent before physical removal"
        )

        // Also verify consent revocation before expiry + `refreshCommunicationConsent()` fails closed!
        clock.set(baseDate.addingTimeInterval(10))
        _ = await authority.refreshCommunicationConsent()
        let outboundRevLive = await authority.observerLinkSetRevision(observer.sessionID)
        let rawProofBeforeRevoke = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: outboundRevLive,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        let proofBeforeRevoke = try XCTUnwrap(rawProofBeforeRevoke)
        XCTAssertEqual(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: proofBeforeRevoke) { "live-before-revoke" },
            "live-before-revoke"
        )
        consent.replace([])
        _ = await authority.refreshCommunicationConsent()
        XCTAssertThrowsError(
            try DomainAgentSessionLinkHandoffProof.withValidatedProofs(membership: proofBeforeRevoke) { "stale-revoked" },
            "revoked off-page scoped zero-row proof must fail closed even after refreshCommunicationConsent restamps freshness"
        )
    }

    func testProofMintedAfterConsentRefreshAgainstPreRefreshInventoryIsRejected() async throws {
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = Date(timeIntervalSince1970: 2000)
            func now() -> Date {
                lock.withLock { value }
            }

            func set(_ next: Date) {
                lock.withLock { value = next }
            }
        }
        let clock = ClockBox()
        let authority = makeAuthority(now: { clock.now() })
        let consent = DomainDelegationScopeLinkConsent()
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)

        let observer = makeEndpoint(windowID: 1)
        let liveTargetL1 = makeEndpoint(windowID: 2)
        // Leave L2 communication-ineligible so communication.scopedPairs never touches observer.
        let scopedTargetL2 = makeEndpoint(windowID: 3)
        let scopeID = UUID()
        let baseDate = clock.now()
        let expiry = baseDate.addingTimeInterval(60)
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: scopedTargetL2.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry),
                origin: .user,
                grantedAt: baseDate
            )
        ])

        let grantL1 = try await activateLink(authority, observer: observer, target: liveTargetL1)
        _ = try await activateLink(authority, observer: observer, target: scopedTargetL2, sourceScopeID: scopeID)

        // Capture pre-refresh inventory with BOTH live L1 and off-page scoped L2 (count == 2).
        let preInputs = await authority.projectionInputs(forEndpoint: observer)
        XCTAssertEqual(preInputs.outbound.items.count, 2)
        let preOutRev = preInputs.outbound.linkSetRevision
        let commRev = await authority.communicationRevision(for: observer)

        // 1. Expire L2, run `refreshCommunicationConsent()` BEFORE physical removal, THEN try to
        //    mint a proof against the OLD pre-refresh inventory with only L1 rendered: MUST FAIL!
        clock.set(expiry.addingTimeInterval(1))
        let expiryTouched = await authority.refreshCommunicationConsent()
        XCTAssertTrue(expiryTouched.contains(observer))
        let staleAfterExpiry = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: preOutRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleAfterExpiry, "proof minted AFTER consent-expiry refresh against pre-refresh inventory must be rejected")

        // Fresh inventory after refresh has ONLY live L1 (count == 1) and mints cleanly!
        let postExpiryInputs = await authority.projectionInputs(forEndpoint: observer)
        XCTAssertEqual(postExpiryInputs.outbound.items.count, 1)
        XCTAssertGreaterThan(postExpiryInputs.outbound.linkSetRevision, preOutRev)
        let freshAfterExpiry = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: postExpiryInputs.outbound.linkSetRevision,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNotNil(freshAfterExpiry)

        // 2. Also test consent revocation (new scoped L3) + refresh BEFORE removal -> stale pre-revoke mint fails!
        let scopedTargetL3 = makeEndpoint(windowID: 4)
        let scope3 = UUID()
        consent.replace([
            DomainDelegationScopeGrant(
                id: scope3,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: scopedTargetL3.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: clock.now().addingTimeInterval(300)),
                origin: .user,
                grantedAt: clock.now()
            )
        ])
        _ = try await activateLink(authority, observer: observer, target: scopedTargetL3, sourceScopeID: scope3)
        let preRevokeOutRev = await authority.observerLinkSetRevision(observer.sessionID)
        consent.replace([])
        let revokeTouched = await authority.refreshCommunicationConsent()
        XCTAssertTrue(revokeTouched.contains(observer))
        let staleAfterRevoke = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: preRevokeOutRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleAfterRevoke, "proof minted AFTER consent-revocation refresh against pre-refresh inventory must be rejected")
    }

    func testReinstallBeforeRefreshAndClockCrossingDuringConsentRefreshRejectStalePreRefreshInventory() async throws {
        // Route A: Same-owner `installScopeConsent` reinstall after expiry (before `refreshCommunicationConsent`)
        // must be an O(1) idempotent no-op that NEVER wipes elapsed deadlines or hides the revision bump!
        final class StepClock: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            private var scripted: [Date] = []
            init(_ initial: Date) {
                value = initial
            }

            func now() -> Date {
                lock.withLock {
                    if !scripted.isEmpty {
                        value = scripted.removeFirst()
                    }
                    return value
                }
            }

            func set(_ next: Date) {
                lock.withLock {
                    scripted.removeAll()
                    value = next
                }
            }

            func enqueue(_ dates: [Date]) {
                lock.withLock { scripted.append(contentsOf: dates) }
            }
        }
        let baseDate = Date(timeIntervalSince1970: 3000)
        let expiry = baseDate.addingTimeInterval(60)
        let clock = StepClock(baseDate)
        let authority = makeAuthority(now: { clock.now() })
        let consent = DomainDelegationScopeLinkConsent()
        let installedA = await authority.installScopeConsent(consent)
        XCTAssertTrue(installedA)

        let observer = makeEndpoint(windowID: 1)
        let liveL1 = makeEndpoint(windowID: 2)
        let scopedL2 = makeEndpoint(windowID: 3)
        let scope2 = UUID()
        consent.replace([
            DomainDelegationScopeGrant(
                id: scope2,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: scopedL2.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        let grantL1 = try await activateLink(authority, observer: observer, target: liveL1)
        _ = try await activateLink(authority, observer: observer, target: scopedL2, sourceScopeID: scope2)

        let preOutRev = await authority.observerLinkSetRevision(observer.sessionID)
        let commRev = await authority.communicationRevision(for: observer)

        // Advance past expiry, then reinstall same-owner `consent` BEFORE `refreshCommunicationConsent`!
        clock.set(expiry.addingTimeInterval(1))
        let syncBeforeReinstall = await authority.test_outboundFreshnessSyncCalls
        let reinstalledA = await authority.installScopeConsent(consent)
        XCTAssertTrue(reinstalledA)
        let syncAfterReinstall = await authority.test_outboundFreshnessSyncCalls
        XCTAssertEqual(syncAfterReinstall - syncBeforeReinstall, 0, "same-owner reinstall must be O(1) idempotent and never restamp caches")

        // Even before refresh, stale pre-expiry proof minting MUST fail!
        let staleAfterReinstallBeforeRefresh = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: preOutRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleAfterReinstallBeforeRefresh, "reinstalling same consent must not restamp elapsed deadline")

        // Now refresh -> MUST advance `observerLinkSetRevision`, rejecting stale pre-refresh inventory!
        _ = await authority.refreshCommunicationConsent()
        let postReinstallRefreshRev = await authority.observerLinkSetRevision(observer.sessionID)
        XCTAssertGreaterThan(postReinstallRefreshRev, preOutRev, "refresh after reinstall must still advance outboundLinkSetRevision")
        let staleAfterReinstallAndRefresh = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: preOutRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleAfterReinstallAndRefresh)

        // Route B: Clock crossing / single-date sampling during `refreshCommunicationConsent`:
        // install fresh scoped L3 with expiry2, then script clock to cross expiry2 on the very next read!
        let scopedL3 = makeEndpoint(windowID: 4)
        let scope3 = UUID()
        let base2 = expiry.addingTimeInterval(10)
        let expiry2 = base2.addingTimeInterval(60)
        clock.set(base2)
        consent.replace([
            DomainDelegationScopeGrant(
                id: scope3,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: scopedL3.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry2),
                origin: .user,
                grantedAt: base2
            )
        ])
        _ = await authority.refreshCommunicationConsent()
        _ = try await activateLink(authority, observer: observer, target: scopedL3, sourceScopeID: scope3)
        let revBeforeCross = await authority.observerLinkSetRevision(observer.sessionID)

        // Script clock: first `now()` inside `refreshCommunicationConsent` is BEFORE expiry2,
        // second `now()` (if any second read occurred) would cross AFTER expiry2!
        // Because refresh samples `date` ONCE and compares `previous != next`:
        // - Call 1 at `expiry2 - 1` keeps cache intact (no missed crossing).
        // - Call 2 at `expiry2 + 1` detects expiry cleanly and advances `observerLinkSetRevision`!
        clock.enqueue([expiry2.addingTimeInterval(-1), expiry2.addingTimeInterval(1)])
        _ = await authority.refreshCommunicationConsent()
        let revAfterPreCross = await authority.observerLinkSetRevision(observer.sessionID)
        XCTAssertEqual(revAfterPreCross, revBeforeCross, "single-date sample before expiry must not erase deadline via a second clock read")
        // Now the clock is at `expiry2 + 1`; proof minting before refresh fails closed!
        let staleBeforeSecondRefresh = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revBeforeCross,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleBeforeSecondRefresh, "deadline must remain intact after pre-crossing refresh so expiry is never lost")
        // Second refresh observes `expiry2 + 1` and advances revision!
        _ = await authority.refreshCommunicationConsent()
        let revAfterCross = await authority.observerLinkSetRevision(observer.sessionID)
        XCTAssertGreaterThan(revAfterCross, revBeforeCross)
        let staleAfterCrossRefresh = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revBeforeCross,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: [grantL1.reference]
        )
        XCTAssertNil(staleAfterCrossRefresh)
    }

    func testCommunicationPageExtremeOffsetsWithExclusionsAndStaleRevisionNeverOverflow() async throws {
        let baseDate = Date(timeIntervalSince1970: 4000)
        let authority = makeAuthority(now: { baseDate })
        let consent = DomainDelegationScopeLinkConsent()
        let installedA = await authority.installScopeConsent(consent)
        XCTAssertTrue(installedA)

        let hub = makeEndpoint(windowID: 1)
        let peers = (0 ..< 5).map { makeEndpoint(windowID: $0 + 2) }
        var eligibility: [UUID: DomainAgentSessionLinkEndpointIdentity?] = [hub.sessionID: hub]
        for peer in peers {
            eligibility[peer.sessionID] = peer
        }
        _ = await authority.updateCommunicationEligibility(eligibility)

        var refs: [DomainAgentSessionLinkReference] = []
        for peer in peers {
            let rawState = await authority.pairState(between: hub, and: peer)
            let state = try XCTUnwrap(rawState)
            let res = try await authority.reservePairEdit(expected: state, edit: .confirm(first: .messages, second: .messages))
            let committed = try await authority.commitPairEdit(res)
            try refs.append(XCTUnwrap(committed.state.grants.values.first?.reference))
        }
        let commRev = await authority.communicationRevision(for: hub)

        // 1. Int.max and Int.max - 1 with 1 exclusion and 2 exclusions must NEVER overflow, must do
        //    0 scan visits, and must preserve exact revision and eligiblePeerCount!
        for offset in [Int.max, Int.max - 1] {
            for exclusionCount in [1, 2] {
                let excluded = Set(refs.prefix(exclusionCount))
                let visitsBefore = await authority.test_communicationPeerScanVisits
                let page = await authority.communicationPage(
                    for: hub,
                    offset: offset,
                    limit: 12,
                    excludingReferences: excluded
                )
                let visitsAfter = await authority.test_communicationPeerScanVisits
                XCTAssertEqual(page?.communicationRevision, commRev)
                XCTAssertEqual(page?.eligiblePeerCount, 5 - exclusionCount)
                XCTAssertEqual(page?.items, [])
                XCTAssertEqual(visitsAfter - visitsBefore, 0)
            }
        }

        // 2. Stale consent revision at Int.max with 1 and 2 exclusions must STILL fail closed (`nil`)!
        let scopedPeer = makeEndpoint(windowID: 9)
        _ = await authority.updateCommunicationEligibility([scopedPeer.sessionID: scopedPeer])
        let scopeID = UUID()
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: hub.sessionID,
                kind: .session(targetSessionID: scopedPeer.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: baseDate.addingTimeInterval(300)),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = try await activateLink(authority, observer: hub, target: scopedPeer, sourceScopeID: scopeID)
        // Advance consent publication revision without calling refresh -> stale consent revision!
        consent.replace([])
        for offset in [Int.max, Int.max - 1] {
            for exclusionCount in [1, 2] {
                let stalePage = await authority.communicationPage(
                    for: hub,
                    offset: offset,
                    limit: 12,
                    excludingReferences: Set(refs.prefix(exclusionCount))
                )
                XCTAssertNil(stalePage, "stale consent revision must still fail closed at extreme offsets")
            }
        }

        // 3. After consent refresh, readiness withdrawal at Int.max must STILL fail closed (`nil`)!
        _ = await authority.refreshCommunicationConsent()
        _ = authority.communicationReadiness.sample([peers[0].sessionID: nil])
        let withdrawnPage = await authority.communicationPage(
            for: hub,
            offset: Int.max,
            limit: 12,
            excludingReferences: Set(refs.prefix(2))
        )
        XCTAssertNil(withdrawnPage, "readiness withdrawal must still fail closed at Int.max offset")
    }

    func testFreshnessRefreshTracksExactLinkPermissionAndRejectsZeroRowProofWhenGrantLacksControl() async throws {
        let baseDate = Date(timeIntervalSince1970: 5000)
        let expiry = baseDate.addingTimeInterval(300)
        let authority = makeAuthority(now: { baseDate })
        let consent = DomainDelegationScopeLinkConsent()
        let installed = await authority.installScopeConsent(consent)
        XCTAssertTrue(installed)

        let observer = makeEndpoint(windowID: 1)
        let target = makeEndpoint(windowID: 2)
        let otherTarget = makeEndpoint(windowID: 3)
        let scopeID = UUID()

        // 1. Install a valid permitting grant `S` and activate the sole scoped outbound link.
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: target.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = try await activateLink(authority, observer: observer, target: target, sourceScopeID: scopeID)
        let initialOutRev = await authority.observerLinkSetRevision(observer.sessionID)
        let commRev = await authority.communicationRevision(for: observer)
        let validZeroRowProof = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: initialOutRev,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        XCTAssertNotNil(validZeroRowProof, "valid permitting grant must mint zero-row proof")

        // 2. Replace `S` under the SAME ID with an UNEXPIRED grant lacking `.control`.
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: target.sessionID),
                capabilities: [.observe],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry.addingTimeInterval(60)),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = await authority.refreshCommunicationConsent()
        let revAfterDowngrade = await authority.observerLinkSetRevision(observer.sessionID)
        XCTAssertGreaterThan(revAfterDowngrade, initialOutRev)

        let deniedLackingControl = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revAfterDowngrade,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        XCTAssertNil(
            deniedLackingControl,
            "unexpired grant under the same ID lacking `.control` must never pass zero-row proof after refresh"
        )

        // 3. Replace `S` under the SAME ID with an unexpired grant that HAS `.control` but points
        //    to a DIFFERENT target -> must STILL reject zero-row proof after refresh!
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: otherTarget.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry.addingTimeInterval(120)),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = await authority.refreshCommunicationConsent()
        let revAfterWrongTarget = await authority.observerLinkSetRevision(observer.sessionID)
        let deniedWrongTarget = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revAfterWrongTarget,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        XCTAssertNil(
            deniedWrongTarget,
            "unexpired grant under the same ID for a different target must never pass zero-row proof after refresh"
        )

        // 4. Replace `S` with non-unrestricted `.allSessions` -> must STILL reject zero-row proof!
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .allSessions,
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry.addingTimeInterval(180)),
                origin: .user,
                grantedAt: baseDate,
                unrestricted: false
            )
        ])
        _ = await authority.refreshCommunicationConsent()
        let revAfterRestrictedAll = await authority.observerLinkSetRevision(observer.sessionID)
        let deniedRestrictedAll = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revAfterRestrictedAll,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        XCTAssertNil(
            deniedRestrictedAll,
            "non-unrestricted `.allSessions` grant under the same ID must never pass zero-row proof after refresh"
        )

        // 5. Restoring a valid permitting grant under `S` + refresh re-enables zero-row proof minting.
        consent.replace([
            DomainDelegationScopeGrant(
                id: scopeID,
                granteeSessionID: observer.sessionID,
                kind: .session(targetSessionID: target.sessionID),
                capabilities: [.observe, .control, .restructure],
                guardrails: DomainDelegationScopeGuardrails(expiresAt: expiry.addingTimeInterval(240)),
                origin: .user,
                grantedAt: baseDate
            )
        ])
        _ = await authority.refreshCommunicationConsent()
        let revAfterRestore = await authority.observerLinkSetRevision(observer.sessionID)
        let restoredZeroRowProof = await authority.membershipProof(
            for: observer,
            outboundLinkSetRevision: revAfterRestore,
            communicationRevision: commRev,
            requiresOutbound: true,
            requiresConnections: false,
            renderedPeerSessionIDs: [],
            renderedOutboundReferences: []
        )
        XCTAssertNotNil(restoredZeroRowProof, "restoring a valid permitting grant must re-enable zero-row proof minting")
    }

    func testAuthorityServesGrantsSnapshotsAndRevocationWhileMainThreadIsBlocked() async throws {
        final class MainThreadBlockGate: @unchecked Sendable {
            private let release = DispatchSemaphore(value: 0)

            func blockMainThread() async {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { [release] in
                        continuation.resume()
                        release.wait()
                    }
                }
            }

            func releaseMainThread() {
                release.signal()
            }
        }

        let gate = MainThreadBlockGate()
        await gate.blockMainThread()
        defer { gate.releaseMainThread() }

        let authority = makeAuthority()
        let observer = makeEndpoint(windowID: 1)
        let target = makeEndpoint(windowID: 2)
        let grant = try await activateLink(authority, observer: observer, target: target)

        let publishOutcome = await authority.publishTargetSnapshot(
            endpoint: target,
            snapshot: makeSnapshot(sessionID: target.sessionID, status: .running),
            sourcePublicationSequence: 2
        )
        guard case .accepted = publishOutcome else {
            return XCTFail("Expected accepted snapshot publication while main is blocked, got \(publishOutcome)")
        }

        let presentation = await authority.presentationSnapshot(additionalEndpoints: [observer, target])
        XCTAssertEqual(presentation.inputs[observer]?.outbound.items.map(\.linkID), [grant.id])
        XCTAssertTrue(presentation.activeOutboundObserverEndpoints.contains(observer))

        let pollAuth = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        )
        guard case let .success(lease) = pollAuth else {
            return XCTFail("Expected monitorPoll authorization while main is blocked, got \(pollAuth)")
        }
        XCTAssertEqual(lease.linkID, grant.id)

        _ = await authority.revoke(linkID: grant.id, generation: grant.generation, reason: .userRequested)
        let postRevoke = await authority.authorize(
            operation: .monitorPoll,
            observerEndpoint: observer,
            targetSessionID: target.sessionID
        )
        XCTAssertEqual(postRevoke, .failure(.noActiveLink))
    }
}
