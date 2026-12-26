import Foundation
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import XCTest

final class AgentSessionLinkTurnBudgetRuntimeTests: XCTestCase {
    func testOrderedWriterLinearizesResetXResetYDebitAndLateX() async throws {
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        let writer = AgentSessionLinkTurnBudgetWriter(backing: backing)

        let sessionX = UUID()
        let sessionY = UUID()
        let sessionZ = UUID()
        let pairXY = try XCTUnwrap(DomainAgentSessionLinkPairKey(sessionX, sessionY))
        let pairXZ = try XCTUnwrap(DomainAgentSessionLinkPairKey(sessionX, sessionZ))
        let pairYZ = try XCTUnwrap(DomainAgentSessionLinkPairKey(sessionY, sessionZ))

        _ = await writer.ensureTable()
        _ = await writer.spendTurn(pair: pairXY, limit: 2)
        _ = await writer.spendTurn(pair: pairXZ, limit: 2)
        _ = await writer.spendTurn(pair: pairYZ, limit: 2)

        // Submit synchronously in exact order: reset X, reset Y, debit XY, late reset X.
        writer.submitResetSession(sessionX)
        writer.submitResetSession(sessionY)
        let debitTask = Task { await writer.spendTurn(pair: pairXY, limit: 2) }
        await writer.drain()
        let debitResult = try await debitTask.value.get()
        guard case let .debited(debitedRecord) = debitResult else {
            return XCTFail("Expected debit after reset X and reset Y to succeed")
        }
        XCTAssertEqual(debitedRecord.used, 1)

        // Now a late reset X resets XY back to 0 and bumps revision strictly higher.
        let lateReset = try await writer.resetSession(sessionX).get()
        XCTAssertEqual(lateReset.count, 1)
        XCTAssertEqual(lateReset[0].pair.domainPairKey, pairXY)
        XCTAssertEqual(lateReset[0].used, 0)
        XCTAssertGreaterThan(lateReset[0].revision, debitedRecord.revision)
    }

    @AgentSessionActor
    func testRetainedLocalComposerSettlementFiresResetSinkExactlyOnce() async {
        let lock = NSLock()
        nonisolated(unsafe) var settled: [(UUID, UUID)] = []
        let previousSink = AgentSessionLinkTurnBudgetLocalResetSink.setHandler { sessionID, token in
            lock.withLock { settled.append((sessionID, token)) }
        }
        defer { _ = AgentSessionLinkTurnBudgetLocalResetSink.setHandler(previousSink) }

        let sessionID = UUID()
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let binding = AgentPersistentSessionBindingIdentity(
            tabID: session.tabID,
            sessionID: sessionID,
            generation: UUID(),
            workspaceID: UUID()
        )
        session.bindingRestoration.persistentSessionBindingIdentity = binding

        // Retained local composer row fires sink once; reusing the same token is ignored.
        let item1 = AgentChatItem(kind: .user, text: "User follow-up", sequenceIndex: 0)
        session.items = [item1]
        let token1 = session.registerLocalComposerCandidate(itemID: item1.id, at: 0)
        XCTAssertTrue(session.settleLocalComposerOrigin(token1, disposition: .retained))
        XCTAssertFalse(session.settleLocalComposerOrigin(token1, disposition: .retained))
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled[0].0, sessionID)
        XCTAssertEqual(settled[0].1, token1)

        // Rolled-back local composer row must NOT fire reset sink.
        let item2 = AgentChatItem(kind: .user, text: "Rolled back", sequenceIndex: 1)
        session.items = [item1, item2]
        let token2 = session.registerLocalComposerCandidate(itemID: item2.id, at: 1)
        XCTAssertFalse(session.settleLocalComposerOrigin(token2, disposition: .rolledBack))
        XCTAssertEqual(settled.count, 1)

        // Cross-session attributed row (non-local provenance) must NOT fire reset sink.
        var nonLocal = AgentChatItem(kind: .user, text: "Cross-session", sequenceIndex: 2)
        nonLocal.crossSessionAttribution = AgentCrossSessionAttribution(
            sourceSessionID: UUID(),
            sourceName: "Peer",
            linkID: UUID()
        )
        session.items = [item1, item2, nonLocal]
        let token3 = session.registerLocalComposerCandidate(itemID: nonLocal.id, at: 2)
        XCTAssertFalse(session.settleLocalComposerOrigin(token3, disposition: .retained))
        XCTAssertEqual(settled.count, 1)
    }

    @AgentSessionActor
    func testMixedBatchAllowedMessageSourceDefersNonPayingPeerAndPreservesDebitOnStrip() async throws {
        let observerID = UUID()
        let peerB = UUID()
        let peerC = UUID()
        let observerEndpoint = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: observerID,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        let endpointB = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: peerB,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        let endpointC = DomainAgentSessionLinkEndpointIdentity(
            windowID: 1,
            workspaceID: UUID(),
            tabID: UUID(),
            sessionID: peerC,
            persistentBindingGeneration: UUID(),
            bindingTransitionGeneration: 1
        )
        let refB = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let refC = DomainAgentSessionLinkReference(linkID: UUID(), generation: 1)
        let queueEpoch = UUID()
        let now = Date()
        let msgB = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: queueEpoch, reference: refB, messageSequence: 1),
            sourceEndpoint: endpointB,
            observerEndpoint: observerEndpoint,
            queuedAt: now,
            body: "Message from exhausted B",
            kind: .peer,
            proofDirection: .pair
        )
        let msgC = AgentSessionLinkPassiveStatusNotices.PendingOverseerMessage(
            occurrence: .init(queueEpoch: queueEpoch, reference: refC, messageSequence: 2),
            sourceEndpoint: endpointC,
            observerEndpoint: observerEndpoint,
            queuedAt: now.addingTimeInterval(1),
            body: "Message from eligible C",
            kind: .peer,
            proofDirection: .pair
        )
        let communicationPeers: [AgentSessionLinkPassiveStatusNotices.CommunicationPeer] = [
            .init(endpoint: endpointB, references: [refB], membershipGeneration: 1),
            .init(endpoint: endpointC, references: [refC], membershipGeneration: 1)
        ]
        let snapshot = AgentSessionLinkPassiveStatusNotices.Snapshot(
            observerEndpoint: observerEndpoint,
            queueEpoch: queueEpoch,
            queueRevision: 2,
            linkSetRevision: 1,
            communicationRevision: 1,
            isEnabled: true,
            isDeliverable: false,
            isCommunicationDeliverable: true,
            entries: [],
            attentionRequests: [],
            overseerMessages: [msgB, msgC],
            communicationPeers: communicationPeers,
            unacknowledgedOverflowCount: 0,
            overflowProduced: 0,
            autoWakeLanes: []
        )

        let inventory = AgentSessionLinkPromptInventory(
            observerSessionID: observerID,
            linkSetRevision: 1,
            items: [],
            communicationRevision: 1,
            eligiblePeerCount: 2,
            connections: [
                .init(sessionID: peerB, name: "Peer B", yourLevel: .messages, peerLevel: .messages),
                .init(sessionID: peerC, name: "Peer C", yourLevel: .messages, peerLevel: .messages)
            ],
            communicationPeers: communicationPeers
        )
        let epoch = AgentSessionLinkPromptEpoch(
            endpoint: observerEndpoint,
            allowsSupplement: true,
            allowsCommunicationSupplement: true,
            agentKind: .codexExec
        )
        let store = AgentSessionLinkOutboundPromptClaimStore()
        let dispatchID = AgentSessionLinkPromptDispatchID.autoWake(wakeID: UUID())

        // Restrict message rendering to paying pair C: B's message must be deferred without receipt!
        let outcome = store.claimOutcome(
            dispatchID: dispatchID,
            epoch: epoch,
            inventory: inventory,
            passiveNotices: snapshot,
            allowsOverseerMessages: true,
            allowsPeerMessages: true,
            allowedOverseerMessageSourceSessionID: peerC,
            render: AgentSessionLinkPrompts.rendered
        )
        let claim = try XCTUnwrap(outcome.claim)
        XCTAssertEqual(claim.overseerMessage?.sourceEndpoint, endpointC)
        XCTAssertTrue(claim.fragment.contains("Message from eligible C"))
        XCTAssertFalse(claim.fragment.contains("Message from exhausted B"))
        XCTAssertEqual(claim.passive?.receipt.deliveredOverseerMessageOccurrences.count, 1)
        XCTAssertEqual(claim.passive?.receipt.deliveredOverseerMessageOccurrences.first?.reference, refC)

        // Attach committed turn-budget debit and verify it survives stripping & baselineOnly.
        let pairAC = try XCTUnwrap(DomainAgentSessionLinkPairKey(observerID, peerC))
        let occC = try XCTUnwrap(claim.overseerMessage?.occurrence)
        let debit = AgentSessionLinkTurnBudgetDebit(
            pair: pairAC,
            logicalDispatchID: dispatchID.rawValue,
            cause: .wakeMessage(occC),
            committedRevision: 1,
            usedAfterDebit: 1,
            effectiveLimitAtDebit: 2
        )
        let bound = try XCTUnwrap(store.attachTurnBudgetDebit(debit, to: claim))
        XCTAssertEqual(bound.turnBudgetDebit, debit)
        XCTAssertEqual(bound.baselineOnly.turnBudgetDebit, debit)
        XCTAssertEqual(bound.strippingOverseerMessage?.turnBudgetDebit, debit)
    }

    func testThreePairCycleIsBoundedToThreeNWhileIndependentPairProgresses() async throws {
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        let writer = AgentSessionLinkTurnBudgetWriter(backing: backing)
        _ = await writer.ensureTable()

        let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
        let ab = try XCTUnwrap(DomainAgentSessionLinkPairKey(a, b))
        let bc = try XCTUnwrap(DomainAgentSessionLinkPairKey(b, c))
        let ca = try XCTUnwrap(DomainAgentSessionLinkPairKey(c, a))
        let de = try XCTUnwrap(DomainAgentSessionLinkPairKey(d, e))

        let limit = 3
        var cycleTurns = 0
        // Drive the 3-pair cycle (A<->B, B<->C, C<->A) until quiescence.
        for _ in 0 ..< 20 {
            var progressed = false
            for pair in [ab, bc, ca] {
                if case .debited = try await writer.spendTurn(pair: pair, limit: limit).get() {
                    cycleTurns += 1
                    progressed = true
                }
            }
            if !progressed { break }
        }
        XCTAssertEqual(cycleTurns, 3 * limit, "3-pair cycle must be bounded to exactly 3*N turns")

        // Independent pair D<->E still progresses freely while A-B-C are all held.
        let independent = try await writer.spendTurn(pair: de, limit: limit).get()
        guard case let .debited(record) = independent else {
            return XCTFail("Independent pair D-E must progress while cycle A-B-C is held")
        }
        XCTAssertEqual(record.used, 1)
    }

    func testSynchronousSubmitSpendBeforeSubmitResetPreservesExactSubmissionOrder() async throws {
        let backing = InMemoryAgentSessionLinkTurnBudgetBacking()
        let writer = AgentSessionLinkTurnBudgetWriter(backing: backing)
        _ = await writer.ensureTable()

        let sessionA = UUID()
        let sessionB = UUID()
        let pairAB = try XCTUnwrap(DomainAgentSessionLinkPairKey(sessionA, sessionB))

        // Submit spend synchronously BEFORE submitting reset synchronously on the next line.
        // Because `submitSpendTurn` enqueues before yielding, reset MUST observe and reset the
        // debited row (revision 2, used 0) rather than cutting ahead of the spend.
        let pendingSpend = writer.submitSpendTurn(pair: pairAB, limit: 2)
        let resetLock = NSLock()
        nonisolated(unsafe) var resetResult: Result<[OverseerTurnUsageRecord], Error>?
        writer.submitResetSession(sessionA) { result in
            resetLock.withLock { resetResult = result }
        }
        await writer.drain()

        let spendOutcome = try await pendingSpend.value().get()
        guard case let .debited(debited) = spendOutcome else {
            return XCTFail("Expected synchronous spend to debit 1 credit")
        }
        XCTAssertEqual(debited.used, 1)
        XCTAssertEqual(debited.revision, 1)

        let unwrappedReset = try XCTUnwrap(resetLock.withLock { resetResult }).get()
        XCTAssertEqual(unwrappedReset.count, 1)
        XCTAssertEqual(unwrappedReset[0].used, 0)
        XCTAssertEqual(unwrappedReset[0].revision, 2)
        let finalRows = try await writer.readUsage(pairs: [pairAB]).get()
        XCTAssertEqual(finalRows.first?.used, 0)
        XCTAssertEqual(finalRows.first?.revision, 2)
    }
}
