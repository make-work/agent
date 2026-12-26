import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest

final class AgentTabSessionSubStatesTests: XCTestCase {
    @AgentSessionActor
    func testComputerUseReadinessSignalsBothEdgesButNotUnrelatedNegotiation() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let previous = AgentSessionLinkCandidateReadinessSignal.onChange
        defer { AgentSessionLinkCandidateReadinessSignal.onChange = previous }
        let sessionID = UUID()
        session.installPersistentSessionBinding(.init(tabID: session.tabID, sessionID: sessionID, workspaceID: UUID()))
        var exclusions: [Bool] = []
        AgentSessionLinkCandidateReadinessSignal.onChange = { changedID in
            XCTAssertEqual(changedID, sessionID)
            exclusions.append(
                session.codexComputerUseArmingRequestID != nil || session.isCodexComputerUseArmed
                    || session.codexControllerFeatureState?.computerUseEnabled == true
            )
        }

        session.codexComputerUseArmingRequestID = UUID()
        session.codexComputerUseArmingRequestID = UUID()
        session.codexComputerUseArmingRequestID = nil
        XCTAssertEqual(exclusions, [true, false])
        session.pendingCodexComputerUseActivation = .init(id: UUID(), createdAt: Date())
        session.pendingCodexComputerUseActivation = nil
        XCTAssertEqual(exclusions, [true, false, true, false])
        session.codexControllerFeatureState = .init(
            computerUseEnabled: false, goalSupportEnabled: false, reasoningSummariesEnabled: false, memoriesEnabled: false
        )
        session.codexControllerFeatureState?.computerUseEnabled = true
        session.codexControllerFeatureState?.goalSupportEnabled = true
        session.codexControllerFeatureState = nil
        XCTAssertEqual(exclusions, [true, false, true, false, true, false])
    }

    func testEphemeralToolResultPayloadStoreTracksMonotonicRevisionsAndPrunesStaleIDs() {
        var store = AgentEphemeralToolResultPayloadStore()
        let firstID = UUID()
        let secondID = UUID()

        store.setPayload("raw-1", for: firstID)
        XCTAssertEqual(store.payloadByItemID[firstID], "raw-1")
        XCTAssertEqual(store.revisionByItemID[firstID], 1)

        // Identical write is a no-op and does not advance revision.
        store.setPayload("raw-1", for: firstID)
        XCTAssertEqual(store.revisionByItemID[firstID], 1)

        // Updating payload advances revision; replacing map filters dead IDs and empties.
        store.replaceMap([firstID: "raw-2", secondID: ""], liveItemIDs: [firstID, secondID])
        XCTAssertEqual(store.payloadByItemID, [firstID: "raw-2"])
        XCTAssertEqual(store.revisionByItemID[firstID], 2)
        XCTAssertNil(store.revisionByItemID[secondID])

        store.replaceMap([firstID: "raw-2"], liveItemIDs: [])
        XCTAssertTrue(store.payloadByItemID.isEmpty)
        XCTAssertTrue(store.revisionByItemID.isEmpty)
    }

    @AgentSessionActor
    func testToolResultChangedTwiceInOneEventIsCheckedOnce() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        func raw(_ output: String) -> String {
            #"{"status":"success","output":"\#(output)","exit_code":0}"#
        }
        func set(_ output: String, at index: Int) {
            session.mutateItem(at: index) {
                $0.text = raw(output)
                $0.toolResultJSON = raw(output)
            }
        }
        for index in 0 ..< 2 {
            session.appendItem(.toolResult(name: "read_file", invocationID: UUID(), resultJSON: raw("start"), sequenceIndex: index))
        }
        let ids = session.items.map(\.id)
        XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, [ids[0]: raw("start"), ids[1]: raw("start")])
        let revision = session.nextEphemeralToolResultPayloadRevision

        set("first change", at: 0)
        set("second change", at: 0)

        XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, [ids[0]: raw("second change"), ids[1]: raw("start")])
        XCTAssertEqual(session.ephemeralToolResultPayloadRevisionByItemID[ids[0]], revision)
        XCTAssertEqual(session.nextEphemeralToolResultPayloadRevision, revision + 1, "Two changes before a read need one check")

        set("changed, then removed", at: 1)
        session.removeItem(at: 1)
        XCTAssertEqual(session.ephemeralToolResultPayloadByItemID, [ids[0]: raw("second change")], "A removed result must not come back")
    }

    func testACPModelParameterSelectionTrackerAdvancesRevisionOnChangesAndExplicitWrites() {
        var tracker = AgentACPModelParameterSelectionTracker()
        let selection = ACPModelParameterSelection(
            providerID: .openCode,
            baseModelRaw: "claude-sonnet-4-6",
            kind: .thinking,
            configID: "effort",
            valueRaw: "high"
        )
        XCTAssertEqual(tracker.revision(for: selection.identity), 0)

        tracker.selections = [selection]
        let afterAssign = tracker.revision(for: selection.identity)
        XCTAssertGreaterThan(afterAssign, 0)

        // Setting the exact same selections again does not bump revision.
        tracker.selections = [selection]
        XCTAssertEqual(tracker.revision(for: selection.identity), afterAssign)

        // Explicit write bumps revision even for a normalized no-op.
        tracker.recordAcceptedWrite([selection])
        XCTAssertGreaterThan(tracker.revision(for: selection.identity), afterAssign)
    }

    func testSessionRunMetadataPreservesFirstOriginWorkflow() {
        var metadata = AgentSessionRunMetadata()
        let firstWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Initial",
            template: "$ARGUMENTS"
        )
        let secondWorkflow = AgentWorkflowDefinition(
            customID: UUID(),
            displayName: "Follow-up",
            template: "$ARGUMENTS"
        )
        let t0 = Date(timeIntervalSinceReferenceDate: 100)
        let t1 = Date(timeIntervalSinceReferenceDate: 200)

        XCTAssertFalse(metadata.recordIfAccepted(wasActiveBeforeStart: true, dispatchAccepted: true, workflow: firstWorkflow, startedAt: t0))
        XCTAssertTrue(metadata.recordIfAccepted(wasActiveBeforeStart: false, dispatchAccepted: true, workflow: firstWorkflow, startedAt: t0))
        XCTAssertEqual(metadata.originWorkflowID, firstWorkflow.id)
        XCTAssertEqual(metadata.originWorkflowDisplayName, "Initial")
        XCTAssertEqual(metadata.lastRunStartedAt, t0)

        XCTAssertTrue(metadata.recordAccepted(workflow: secondWorkflow, startedAt: t1))
        XCTAssertEqual(metadata.originWorkflowID, firstWorkflow.id)
        XCTAssertEqual(metadata.originWorkflowDisplayName, "Initial")
        XCTAssertEqual(metadata.lastRunStartedAt, t1)
    }

    func testRestorationStateRemapsAuthoritativeProofOnlyAcrossSingleRefusedTransition() {
        var state = AgentTabSessionRestorationState()
        let binding = AgentPersistentSessionBindingIdentity(tabID: UUID(), sessionID: UUID())
        state.persistentSessionBindingIdentity = binding
        state.bindingTransitionGeneration = 1
        let originalToken = AgentSessionRestorationBindingToken(bindingIdentity: binding, bindingTransitionGeneration: 1)
        let previousReadiness = AgentSessionRestorationReadiness.authoritative(originalToken, .persistedPayloadApplied)

        // Advance generation by 1 and clear readiness to .unbound (simulating refused transition).
        state.bindingTransitionGeneration = 2
        state.restorationReadiness = .unbound
        let remapped = state.remappedReadinessAfterRefusedTransition(previousReadiness)
        XCTAssertEqual(
            remapped,
            .authoritative(
                AgentSessionRestorationBindingToken(bindingIdentity: binding, bindingTransitionGeneration: 2),
                .persistedPayloadApplied
            )
        )

        // Skipping a generation (1 -> 3) must fail closed.
        state.bindingTransitionGeneration = 3
        XCTAssertNil(state.remappedReadinessAfterRefusedTransition(previousReadiness))
    }

    @AgentSessionActor
    func testReadyMessageCheckRunsOncePerBurstAndOnlyWhileActive() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        func waiting(_ text: String, _ delivery: AgentQueuedComposerTurn.Delivery) -> AgentRunPendingInstruction {
            let turn = AgentQueuedComposerTurn(displayText: text, tags: [], workflow: nil, workflowGeneration: 0, delivery: delivery)
            return .init(providerText: text, localDraftText: text, queuedTurn: turn)
        }
        /// Tasks on the session actor run in order, so this returns after any check already scheduled.
        func settle() async {
            await Task { @AgentSessionActor in }.value
        }
        var checks = 0
        session.onSteerWhenReady = { checked in
            XCTAssertTrue(checked === session)
            checks += 1
        }

        session.pendingInstructions = [waiting("idle", .steerWhenReady)]
        session.noteMonitorObservationInputsChanged()
        await settle()
        XCTAssertEqual(checks, 0, "An idle session has nothing to steer")

        session.runState = .running
        session.runState = .waitingForApproval
        session.runState = .running
        session.noteMonitorObservationInputsChanged()
        XCTAssertEqual(checks, 0, "The check waits for the change to settle")
        await settle()
        XCTAssertEqual(checks, 1)

        session.runState = .waitingForApproval
        session.runState = .completed
        await settle()
        XCTAssertEqual(checks, 1, "The run ended before the check")

        session.pendingInstructions = [waiting("later", .afterTurn)]
        session.runState = .running
        await settle()
        XCTAssertEqual(checks, 1, "Messages for the end of the turn need no check")

        session.pendingInstructions = [waiting("first", .afterTurn), waiting("second", .steerWhenReady)]
        XCTAssertTrue(session.holdWaitingMessages())
        XCTAssertFalse(session.holdWaitingMessages())
        XCTAssertEqual(session.pendingInstructions.map { $0.queuedTurn?.delivery }, [.afterTurn, .afterTurn])
        await settle()
        XCTAssertEqual(checks, 1, "A held message no longer sends itself")
    }

    @AgentSessionActor
    func testSteerSlotFollowsLedgerAndRollover() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let ownership = session.beginRunAttempt(source: "steer-slot-test")
        let ledger = AgentACPSteeringAttemptLedger(ownership: ownership, initiallyReady: true)
        let steer = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: nil, targetRunAttemptID: ownership.attemptID, providerText: "steer", attachments: [],
            taggedFileAttachments: [], draftText: "steer", optimisticUserItemID: nil, createdAt: Date()
        )
        XCTAssertFalse(session.acpSteerSlotIsTaken)
        session.acpSteeringAttemptLedger = ledger
        XCTAssertFalse(session.acpSteerSlotIsTaken)

        let refused = UUID()
        XCTAssertNotNil(ledger.reserveBatch(batchID: refused, entries: [steer], writeReceipt: .init()))
        XCTAssertTrue(session.acpSteerSlotIsTaken)
        ledger.releaseInFlight(batchID: refused)
        XCTAssertFalse(session.acpSteerSlotIsTaken, "A refused steer frees the slot")

        let sent = UUID()
        XCTAssertNotNil(ledger.reserveBatch(batchID: sent, entries: [steer], writeReceipt: .init()))
        ledger.finishPrompt(batchID: sent, confirmedMessages: [])
        XCTAssertNil(ledger.inFlight)
        XCTAssertTrue(session.acpSteerSlotIsTaken, "The attempt takes no second steer while its end is pending")
        ledger.close(ownership: ownership, reason: "completed")
        XCTAssertFalse(session.acpSteerSlotIsTaken)

        session.pendingInstructions = [.init(
            providerText: "steer", localDraftText: "steer", acpManagedContext: .init(segments: [steer])
        )]
        XCTAssertTrue(session.acpSteerSlotIsTaken, "A rolled-over steer goes before newer input")
    }

    @AgentSessionActor
    func testNonCancellingSteerReleaseFreesSlotAndTriggersReadyCheck() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let ownership = session.beginRunAttempt(source: "non-cancelling-slot-test")
        let ledger = AgentACPSteeringAttemptLedger(ownership: ownership, initiallyReady: true)
        session.acpSteeringAttemptLedger = ledger
        session.runState = .running

        var checks = 0
        session.onSteerWhenReady = { checked in
            XCTAssertTrue(checked === session)
            checks += 1
        }

        let waitingTurn = AgentQueuedComposerTurn(
            displayText: "second", tags: [], workflow: nil, workflowGeneration: 0, delivery: .steerWhenReady
        )
        session.pendingInstructions = [.init(providerText: "second", localDraftText: "second", queuedTurn: waitingTurn)]
        // Drain the ready check scheduled by queueing `waitingTurn` before verifying slot release.
        await Task { @MainActor in }.value
        XCTAssertEqual(checks, 1)
        checks = 0

        let steer1 = AgentTabSession.ACPSteeringInstruction(
            id: UUID(), targetRunID: nil, targetRunAttemptID: ownership.attemptID, providerText: "first",
            attachments: [], taggedFileAttachments: [], draftText: "first", optimisticUserItemID: nil, createdAt: Date()
        )
        let batch1 = UUID()
        XCTAssertNotNil(ledger.reserveBatch(batchID: batch1, entries: [steer1], writeReceipt: .init()))
        XCTAssertTrue(session.acpSteerSlotIsTaken)

        // Cancel-first default leaves the slot taken after write confirmation.
        ledger.recordConfirmedWrite(batchID: batch1, messages: [])
        XCTAssertTrue(session.acpSteerSlotIsTaken)
        await Task { @AgentSessionActor in }.value
        XCTAssertEqual(checks, 0)

        // Non-cancelling release frees the slot and schedules the waiting-message check.
        ledger.recordConfirmedWrite(batchID: batch1, messages: [], releasesSlot: true)
        XCTAssertFalse(session.acpSteerSlotIsTaken)
        XCTAssertEqual(ledger.phase, .ready)
        await Task { @AgentSessionActor in }.value
        XCTAssertEqual(checks, 1)

        // A second steer can reserve and release immediately while the first RPC is still pending.
        let batch2 = UUID()
        XCTAssertNotNil(ledger.reserveBatch(batchID: batch2, entries: [steer1], writeReceipt: .init()))
        XCTAssertTrue(session.acpSteerSlotIsTaken)
        ledger.recordConfirmedWrite(batchID: batch2, messages: [], releasesSlot: true)
        XCTAssertFalse(session.acpSteerSlotIsTaken)

        // Settling superseded batch 1 must not move the ledger to awaitingTerminal; batch 2 does.
        ledger.finishPrompt(batchID: batch1, confirmedMessages: [])
        XCTAssertEqual(ledger.phase, .ready)
        XCTAssertFalse(session.acpSteerSlotIsTaken)

        ledger.finishPrompt(batchID: batch2, confirmedMessages: [])
        XCTAssertEqual(ledger.phase, .awaitingTerminal)
        XCTAssertTrue(session.acpSteerSlotIsTaken)
    }
}
