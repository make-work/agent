import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import XCTest

final class AgentRunLifecycleContractsTests: XCTestCase {
    func testOwnershipCapturesImmutableTurnEpoch() {
        let sessionID = UUID()
        let epoch = AgentRunTurnEpoch(
            sessionID: sessionID,
            activationID: UUID(),
            registrationGeneration: 7,
            id: UUID(),
            ordinal: 3,
            continuityGeneration: 1,
            transitionKind: .relatedFollowUp
        )
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: sessionID,
            turnEpoch: epoch
        )
        XCTAssertEqual(ownership.turnEpoch, epoch)
        XCTAssertEqual(tracker.activeOwnership?.turnEpoch, epoch)
    }

    func testHeartbeatAdvancesSignalTimeWithoutManufacturingRealProgress() {
        var tracker = AgentRunLifecycleTracker()
        let ownership = tracker.begin(
            tabID: UUID(),
            persistentSessionID: nil,
            timestampUptimeNanoseconds: 100
        )

        guard case let .accepted(providerSnapshot) = tracker.record(
            ownership: ownership,
            kind: .providerEvent,
            stage: .running,
            timestampUptimeNanoseconds: 200
        ) else {
            return XCTFail("Expected provider progress")
        }
        guard case let .accepted(heartbeatSnapshot) = tracker.record(
            ownership: ownership,
            kind: .heartbeat,
            stage: .running,
            timestampUptimeNanoseconds: 300
        ) else {
            return XCTFail("Expected heartbeat")
        }

        XCTAssertEqual(providerSnapshot.lastRealProgressUptimeNanoseconds, 200)
        XCTAssertEqual(heartbeatSnapshot.lastSignalUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastHeartbeatUptimeNanoseconds, 300)
        XCTAssertEqual(heartbeatSnapshot.lastRealProgressUptimeNanoseconds, 200)
    }

    @AgentSessionActor
    func testTerminalCommitRejectsStaleDrainAndDoesNotRepublishResolvedRevision() async throws {
        try await exerciseTerminalCommit(preservingStaleInput: nil)
    }

    @AgentSessionActor
    func testStalePublicationPreservesOnlyEditableQueuedInput() async throws {
        for preserve in [true, false] {
            try await exerciseTerminalCommit(preservingStaleInput: preserve)
        }
    }

    @AgentSessionActor
    func testResolvedTerminalCommitDispatchesOnlyOneQueuedInstruction() async throws {
        try await exerciseTerminalCommit(preservingStaleInput: nil, enqueue: true)
    }

    @AgentSessionActor
    func testTerminalCommitPreservesEndOfTurnOrderingAndPublicationBeforeSuccessor() async throws {
        for usesProviderSuccessor in [false, true] {
            var trace: [String] = []
            let tabID = UUID()
            let lifecycle = AgentRunAttemptLifecycle()
            let ownership = lifecycle.beginAttempt(context: .init(tabID: tabID, persistentSessionID: nil))
            var queued: AgentRunPendingInstruction? = usesProviderSuccessor ? nil : "queued follow-up"
            let publication: AgentRunTerminalPublicationResult = .accepted(successorEpoch: nil)
            let hooks = AgentRunTerminalSessionBinding.Hooks(
                sealQuietCheckIn: { _, _, _, _ in trace.append("sealQuietCheckIn") },
                flushPendingAssistantDelta: { trace.append("flushPendingAssistantDelta") },
                finalizeStreamingItems: { trace.append("finalizeStreamingItems") },
                finalizePendingToolCalls: { _ in trace.append("finalizePendingToolCalls") },
                finalizeNonCodexTurnUsage: { trace.append("finalizeNonCodexTurnUsage") },
                cancelPendingInteractions: { _ in trace.append("cancelPendingInteractions") },
                finalizeAttachments: { _, _ in trace.append("finalizeAttachments") },
                setAgentRunInactive: { trace.append("setAgentRunInactive") },
                prepareTerminalPublication: { trace.append("prepareTerminalPublication") },
                makeTerminalPublicationEnvelope: { _, _, _, _ in nil },
                updateBindings: { trace.append("updateBindings") },
                notifyAgentTurnComplete: { trace.append("notifyAgentTurnComplete") },
                scheduleSave: { trace.append("scheduleSave") },
                publishTerminalCommit: { _, _ in
                    trace.append("publishTerminalCommit")
                    return publication
                },
                startFollowUpRun: { _ in trace.append("startFollowUpRun") },
                onSelfCompactTerminalSettled: { _, _, _ in trace.append("onSelfCompactTerminalSettled") }
            )
            let binding = AgentRunTerminalSessionBinding(
                tabID: tabID, lifecycle: lifecycle, hooks: hooks,
                validatesOwnership: { candidate, runID in lifecycle.isCurrentAttempt(candidate, expectedRunID: runID) },
                providerDrainGeneration: { 0 }, terminalTurnID: { nil },
                queuedFollowUp: { queued }, setFollowUpPending: { _ in },
                removeFirstQueuedFollowUp: {
                    let next = queued
                    queued = nil
                    return next
                },
                appendError: { _ in },
                finishActiveState: { candidate, _, _ in
                    trace.append("finishActiveState")
                    _ = lifecycle.endAttempt(ifCurrent: candidate)
                },
                retainProcessRunIdentity: { _, _ in }, sourceItemsRevision: { 0 },
                assistantDeltaFlushGeneration: { 0 }, latestFailureText: { nil }
            )
            let successor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = usesProviderSuccessor ? .init(
                id: UUID(), transitionKind: .relatedFollowUp,
                consumeAfterPublication: { _, result in
                    XCTAssertEqual(result, publication)
                    trace.append("providerSuccessor")
                    return true
                }
            ) : nil
            let barrier = AgentRunTerminalCommitBarrier()
            let revision = await barrier.commit(.init(
                binding: binding, ownership: ownership, expectedRunID: nil, terminalState: .completed,
                source: "test.terminalOrdering", attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: true, supportsFollowUp: !usesProviderSuccessor,
                providerSuccessor: successor, notifyTurnComplete: true,
                prepareProviderState: {
                    trace.append("prepareProviderState")
                    return nil
                },
                postCommit: { _, _ in trace.append("postCommit") }
            ))
            _ = try XCTUnwrap(revision)
            let common = [
                "flushPendingAssistantDelta", "finalizeStreamingItems", "finalizePendingToolCalls",
                "finalizeNonCodexTurnUsage", "cancelPendingInteractions", "finalizeAttachments",
                "sealQuietCheckIn", "prepareProviderState", "finishActiveState", "setAgentRunInactive",
                "prepareTerminalPublication", "updateBindings", "notifyAgentTurnComplete", "scheduleSave",
                "publishTerminalCommit"
            ]
            let successorOrder = usesProviderSuccessor ? ["providerSuccessor", "postCommit"] : ["postCommit", "startFollowUpRun"]
            XCTAssertEqual(trace, common + successorOrder + ["onSelfCompactTerminalSettled"])
        }
    }

    @AgentSessionActor
    private func exerciseTerminalCommit(preservingStaleInput preserve: Bool?, enqueue: Bool = false) async throws {
        let expected: AgentRunTerminalPublicationResult = preserve == nil ? .accepted(successorEpoch: nil) : .stale
        var starts = 0
        var removed = 0
        var pending = false
        let tabID = UUID()
        let lifecycle = AgentRunAttemptLifecycle()
        let ownership = lifecycle.beginAttempt(
            context: .init(tabID: tabID, persistentSessionID: nil)
        )
        let providerDrainGeneration: UInt64 = 7
        var publicationCount = 0
        var selfCompactTerminalObservations = 0
        let hooks = AgentRunTerminalSessionBinding.Hooks(
            flushPendingAssistantDelta: {},
            finalizeStreamingItems: {},
            finalizePendingToolCalls: { _ in },
            finalizeNonCodexTurnUsage: {},
            cancelPendingInteractions: { _ in },
            finalizeAttachments: { _, _ in },
            setAgentRunInactive: {},
            prepareTerminalPublication: {},
            makeTerminalPublicationEnvelope: { _, _, _, _ in nil },
            updateBindings: {},
            notifyAgentTurnComplete: {},
            scheduleSave: {},
            publishTerminalCommit: { _, _ in
                publicationCount += 1
                return expected
            },
            startFollowUpRun: { _ in starts += 1 },
            onSelfCompactTerminalSettled: { _, result, teardownSettled in
                XCTAssertEqual(result, expected)
                XCTAssertFalse(lifecycle.terminalCommitInProgress)
                XCTAssertTrue(teardownSettled())
                selfCompactTerminalObservations += 1
            }
        )
        let binding = AgentRunTerminalSessionBinding(
            tabID: tabID,
            lifecycle: lifecycle,
            hooks: hooks,
            validatesOwnership: { candidate, expectedRunID in
                lifecycle.isCurrentAttempt(candidate, expectedRunID: expectedRunID)
            },
            providerDrainGeneration: { providerDrainGeneration },
            terminalTurnID: { nil },
            queuedFollowUp: { preserve != nil || enqueue ? "queued" : nil },
            setFollowUpPending: { pending = $0 },
            removeFirstQueuedFollowUp: {
                removed += 1
                return enqueue ? "queued" : nil
            },
            preservesStaleQueuedInput: { preserve == true },
            appendError: { _ in },
            finishActiveState: { candidate, _, _ in
                _ = lifecycle.endAttempt(ifCurrent: candidate)
            },
            retainProcessRunIdentity: { _, _ in },
            sourceItemsRevision: { 3 },
            assistantDeltaFlushGeneration: { 5 },
            latestFailureText: { nil }
        )
        let barrier = AgentRunTerminalCommitBarrier()

        func request(drainGeneration: UInt64) -> AgentRunTerminalCommitBarrier.Request {
            AgentRunTerminalCommitBarrier.Request(
                binding: binding,
                ownership: ownership,
                expectedRunID: nil,
                terminalState: .completed,
                source: "test.terminalCommit",
                attachmentDisposition: .deleteFiles,
                finalizeNonCodexUsage: false,
                supportsFollowUp: preserve != nil || enqueue,
                notifyTurnComplete: false,
                providerDrainGeneration: drainGeneration
            )
        }

        let staleRevision = await barrier.commit(request(drainGeneration: providerDrainGeneration - 1))
        XCTAssertNil(staleRevision)
        XCTAssertEqual(publicationCount, 0)
        XCTAssertNil(lifecycle.lastTerminalCommitRevision)

        let firstCandidate = await barrier.commit(request(drainGeneration: providerDrainGeneration))
        let firstRevision = try XCTUnwrap(firstCandidate)
        XCTAssertEqual(publicationCount, 1)
        XCTAssertEqual(selfCompactTerminalObservations, 1)
        XCTAssertEqual(lifecycle.lastTerminalPublicationResult, expected)
        if let preserve {
            XCTAssertFalse(pending)
            XCTAssertEqual(removed, preserve ? 0 : 1)
        }

        let repeatedCandidate = await barrier.commit(request(drainGeneration: providerDrainGeneration))
        let repeatedRevision = try XCTUnwrap(repeatedCandidate)
        XCTAssertEqual(repeatedRevision, firstRevision)
        XCTAssertEqual(publicationCount, 1)
        if let preserve {
            XCTAssertEqual(removed, preserve ? 0 : 1, "a duplicate cannot discard the next queued instruction")
        }
        if enqueue { XCTAssertEqual(removed, 1) }
        XCTAssertEqual(starts, enqueue ? 1 : 0)
        XCTAssertEqual(selfCompactTerminalObservations, 2, "duplicate path must notify idempotent scheduler")
    }
}
