import AppKit
import Combine
import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptVCS
@_spi(TestSupport) @testable import RepoPromptApp
import XCTest

@MainActor
final class AgentRunMCPToolServiceRespondDiagnosticsTests: XCTestCase {
    func testApprovalRespondRejectsNoncanonicalResponseArgumentsWithoutMutation() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        _ = await fixture.installProviderApproval(kind: .fileChange)
        let pendingInteractionID = await AgentSessionActor.run { fixture.session.pendingApproval?.id }
        let interactionID = try XCTUnwrap(pendingInteractionID)

        let cases: [(String, [String: Value], String)] = [
            (
                "missing response",
                [:],
                "response is required for approval interactions. Provide a top-level scalar string, for example response=\"accept\". No response was applied."
            ),
            (
                "decision only",
                ["decision": .string("accept")],
                "decision is not a supported field for agent_run op=respond. For approval interactions, use the top-level scalar response field, for example response=\"accept\". No response was applied."
            ),
            (
                "non-scalar response",
                ["response": .object(["decision": .string("accept")])],
                "response must be a non-empty top-level scalar string for approval interactions, for example response=\"accept\"; nested response objects are not supported. No response was applied."
            ),
            (
                "response and decision",
                ["response": .string("accept"), "decision": .string("accept")],
                "decision is not a supported field for agent_run op=respond. For approval interactions, use the top-level scalar response field, for example response=\"accept\". No response was applied."
            )
        ]

        for (label, arguments, expectedMessage) in cases {
            let pendingApprovalValue = await AgentSessionActor.run { fixture.session.pendingApproval }
            let pendingApproval = try XCTUnwrap(pendingApprovalValue)
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: interactionID,
                arguments: arguments,
                expectedMessage: expectedMessage,
                label: label
            )
            let afterApproval = await AgentSessionActor.run { fixture.session.pendingApproval }
            XCTAssertEqual(afterApproval, pendingApproval, label)
        }
    }

    func testApprovalRespondInvalidResponseErrorsNameResponseAcrossLiveVariants() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }

        let cases: [(String, () async -> UUID, String)] = [
            (
                "worktree merge",
                { await fixture.installWorktreeMergeReview() },
                "response must be one of: accept, decline, cancel."
            ),
            (
                "permissions",
                { await fixture.installPermissionsRequest() },
                "response must be one of: accept, accept_for_session, decline, cancel."
            ),
            (
                "provider command",
                { await fixture.installProviderApproval(kind: .commandExecution) },
                "response must be one of: accept, accept_for_session, accept_with_amendment, decline, cancel."
            ),
            (
                "provider file change",
                { await fixture.installProviderApproval(kind: .fileChange) },
                "response must be one of: accept, accept_for_session, decline, cancel."
            )
        ]

        for (label, install, expectedMessage) in cases {
            await fixture.clearPendingApprovals()
            let interactionID = await install()
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: interactionID,
                arguments: ["response": .string("invalid")],
                expectedMessage: expectedMessage,
                label: label
            )
            let currentID = await fixture.currentPendingInteractionID()
            XCTAssertEqual(currentID, interactionID, label)
        }
    }

    func testSafeDefaultsOfferOnlyAvailableOneTimeApprovalChoices() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        await AgentSessionActor.run {
            fixture.session.permissionProfile = .mcpSafeDefaults
        }
        let viewModel = fixture.window.agentModeViewModel
        let rawCommand = try await viewModel.runtimeCommand(sessionID: fixture.sessionID)
        let command = try XCTUnwrap(rawCommand)

        let cases: [(AgentApprovalRequestID, Bool, AgentApprovalSessionScope?, [String])] = [
            (.claudeControl("claude"), true, .toolSession, ["accept", "decline", "cancel"]),
            (.acp("acp"), false, nil, ["decline", "cancel"])
        ]
        for (requestID, plainApprove, scope, labels) in cases {
            let request = AgentApprovalRequest(
                requestID: requestID, method: "permission", kind: .commandExecution,
                threadID: "thread", turnID: "turn", itemID: "item",
                plainApproveAvailable: plainApprove, sessionApprovalScope: scope
            )
            let interactionLabels = await AgentSessionActor.run { () -> [String]? in
                fixture.session.clearPendingApprovals()
                fixture.session.enqueuePendingApproval(request)
                return viewModel.test_mcp.mcpPendingInteraction(for: fixture.session)?.options.map(\.label)
            }
            let resolvedLabels = try XCTUnwrap(interactionLabels)
            XCTAssertEqual(resolvedLabels, labels)
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: request.id,
                arguments: ["response": .string("accept_for_session")],
                expectedMessage: "response must be one of: \(labels.joined(separator: ", ")). No response was applied.",
                label: requestID.displayValue
            )
            let (submitted, remainingApproval) = await AgentSessionActor.run { () -> (Bool, AgentApprovalRequest?) in
                let submitted = viewModel.test_interactions?.submitApprovalDecision(
                    command: command, requestID: request.id, decision: .acceptForSession, rememberExplicitSessionApproval: true
                ) ?? false
                return (submitted, fixture.session.pendingApproval)
            }
            XCTAssertFalse(submitted)
            XCTAssertEqual(remainingApproval, request)
        }
    }

    func testClaudeSessionApprovalIsAvailableOnlyToTheExplicitApprovalCard() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let request = AgentApprovalRequest(
            requestID: .claudeControl("claude"), method: "control/can_use_tool", kind: .commandExecution,
            threadID: "thread", turnID: "turn", itemID: "item", sessionApprovalScope: .toolSession
        )
        let viewModel = fixture.window.agentModeViewModel
        let (interactionLabels, allowsSessionApproval) = await AgentSessionActor.run { () -> ([String]?, Bool) in
            fixture.session.permissionProfile = .userConfigured
            fixture.session.enqueuePendingApproval(request)
            let interactionLabels = viewModel.test_mcp.mcpPendingInteraction(for: fixture.session)?.options.map(\.label)
            let allows = AgentSessionInteractionRuntime.allowsApprovalDecision(
                .acceptForSession, request: request, session: fixture.session, rememberExplicitSessionApproval: true
            )
            return (interactionLabels, allows)
        }
        let resolvedLabels = try XCTUnwrap(interactionLabels)
        XCTAssertEqual(resolvedLabels, ["accept", "decline", "cancel"])
        XCTAssertTrue(allowsSessionApproval)
        XCTAssertEqual(request.sessionApprovalLabel, "Allow this tool for this session")
        await assertInvalidParams(
            service: fixture.service,
            sessionID: fixture.sessionID,
            interactionID: request.id,
            arguments: ["response": .string("always_allow")],
            expectedMessage: "response must be one of: accept, decline, cancel. No response was applied.",
            label: "Claude session approval through MCP"
        )
        let remainingApproval = await AgentSessionActor.run { fixture.session.pendingApproval }
        XCTAssertEqual(remainingApproval, request)
    }

    func testApprovalRespondWithStaleInteractionIDReportsCurrentSafeIdentityWithoutMutation() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let currentInteractionID = await fixture.installProviderApproval(kind: .commandExecution, privacySentinels: true)
        let staleInteractionID = UUID()
        let pendingApprovalValue = await AgentSessionActor.run { fixture.session.pendingApproval }
        let pendingApproval = try XCTUnwrap(pendingApprovalValue)
        let expectedMessage = "interaction_id \"\(staleInteractionID.uuidString)\" does not match the current pending approval interaction_id \"\(currentInteractionID.uuidString)\". No response was applied. Call agent_run with op=\"poll\" or op=\"wait\" and session_id=\"\(fixture.sessionID.uuidString)\" to fetch the latest snapshot before responding."

        let arguments: [(String, [String: Value])] = [
            ("missing response", [:]),
            ("empty response", ["response": .string("   ")]),
            ("non-scalar response", ["response": .object(["decision": .string("accept")])]),
            ("decision only", ["decision": .string("accept")]),
            ("response and decision", ["response": .string("accept"), "decision": .string("accept")])
        ]
        for (label, payload) in arguments {
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: staleInteractionID,
                arguments: payload,
                expectedMessage: expectedMessage,
                label: label
            )
            let afterApproval = await AgentSessionActor.run { fixture.session.pendingApproval }
            XCTAssertEqual(afterApproval, pendingApproval, label)
        }
        for sentinel in ControlledApprovalSessionFixture.privacySentinels {
            XCTAssertFalse(expectedMessage.contains(sentinel), sentinel)
        }
    }

    func testHookApprovalStaleInteractionDiagnosticDoesNotLeakMetadata() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let currentInteractionID = try await fixture.installHookApprovalPrivacySentinels()
        let staleInteractionID = UUID()
        let pendingReviewValue = await AgentSessionActor.run { fixture.session.pendingCodexHookReview }
        let pendingReview = try XCTUnwrap(pendingReviewValue)
        let expectedMessage = "interaction_id \"\(staleInteractionID.uuidString)\" does not match the current pending hook_approval interaction_id \"\(currentInteractionID.uuidString)\". No response was applied. Call agent_run with op=\"poll\" or op=\"wait\" and session_id=\"\(fixture.sessionID.uuidString)\" to fetch the latest snapshot before responding."

        await assertInvalidParams(
            service: fixture.service,
            sessionID: fixture.sessionID,
            interactionID: staleInteractionID,
            arguments: ["response": .string("approve_selected")],
            expectedMessage: expectedMessage,
            label: "hook approval stale identity"
        )
        let afterReview = await AgentSessionActor.run { fixture.session.pendingCodexHookReview }
        XCTAssertEqual(afterReview, pendingReview)
        for sentinel in [
            "HOOK_KEY_SENTINEL",
            "HOOK_PATH_SENTINEL",
            "HOOK_HASH_SENTINEL",
            "HOOK_COMMAND_SENTINEL",
            "HOOK_ERROR_SENTINEL"
        ] {
            XCTAssertFalse(expectedMessage.contains(sentinel), sentinel)
        }
    }

    // MARK: - Concurrent approvals

    func testMultiSessionWaitSurfacesEveryConcurrentApproval() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let first = await fixture.installACPApproval(on: fixture.session)
        let (secondLane, secondSession) = try await fixture.makeLane()
        let second = await fixture.installACPApproval(on: secondSession)
        let (runningLane, runningSession) = try await fixture.makeLane()
        await AgentSessionActor.run {
            runningSession.runState = .running
        }
        let lanes = [fixture.sessionID, secondLane, runningLane]

        let value = try await wait(fixture.service, sessionIDs: lanes, timeout: 5)

        XCTAssertEqual(value.objectValue?["interaction_id"]?.stringValue, first.uuidString)
        XCTAssertEqual(
            value.objectValue?["wait"]?.objectValue?["pending_session_ids"],
            .array([.string(runningLane.uuidString)])
        )
        let snapshots = try XCTUnwrap(
            value.objectValue?["snapshots"]?.arrayValue,
            "A ready multi-wait must report every lane, or the second approval stays hidden"
        )
        XCTAssertEqual(snapshots.compactMap { $0.objectValue?["session_id"]?.stringValue }, lanes.map(\.uuidString))
        XCTAssertEqual(
            snapshots.map { $0.objectValue?["interaction_id"]?.stringValue },
            [first.uuidString, second.uuidString, nil]
        )
    }

    func testExpiredLaneDoesNotHideAConcurrentApproval() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let approval = await fixture.installACPApproval(on: fixture.session)
        let (expiredLane, _) = try await fixture.makeLane(controlled: false)

        for lanes in [[expiredLane, fixture.sessionID], [fixture.sessionID, expiredLane]] {
            let value = try await wait(fixture.service, sessionIDs: lanes, timeout: 0)
            XCTAssertEqual(value.objectValue?["session_id"]?.stringValue, fixture.sessionID.uuidString)
            XCTAssertEqual(value.objectValue?["interaction_id"]?.stringValue, approval.uuidString)
        }
    }

    // MARK: - Out-of-order answers

    func testQueuedApprovalsCanBeAnsweredOutOfOrder() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let first = await fixture.installACPApproval(on: fixture.session)
        let second = await fixture.installACPApproval(on: fixture.session)

        // The older approval is already actionable, so a requested wait must not park behind it.
        let afterSecond = try await respond(
            fixture.service, sessionID: fixture.sessionID, interactionID: second,
            arguments: ["wait": .bool(true), "timeout_seconds": .int(5)]
        )
        let remainingAfterSecond = await AgentSessionActor.run { fixture.session.pendingApprovals.map(\.id) }
        XCTAssertEqual(remainingAfterSecond, [first])
        XCTAssertEqual(afterSecond.objectValue?["status"]?.stringValue, "waiting_for_input")
        XCTAssertEqual(afterSecond.objectValue?["interaction_id"]?.stringValue, first.uuidString)

        await assertInvalidParams(
            service: fixture.service,
            sessionID: fixture.sessionID,
            interactionID: second,
            arguments: ["response": .string("accept")],
            expectedMessage: "interaction_id \"\(second.uuidString)\" does not match the current pending approval interaction_id \"\(first.uuidString)\". No response was applied. Call agent_run with op=\"poll\" or op=\"wait\" and session_id=\"\(fixture.sessionID.uuidString)\" to fetch the latest snapshot before responding.",
            label: "repeated answer"
        )
        let remainingAfterRepeat = await AgentSessionActor.run { fixture.session.pendingApprovals.map(\.id) }
        XCTAssertEqual(remainingAfterRepeat, [first])

        let afterFirst = try await respond(fixture.service, sessionID: fixture.sessionID, interactionID: first)
        let remainingAfterFirstEmpty = await AgentSessionActor.run { fixture.session.pendingApprovals.isEmpty }
        XCTAssertTrue(remainingAfterFirstEmpty)
        XCTAssertEqual(afterFirst.objectValue?["status"]?.stringValue, "running")
    }

    func testConcurrentLaneApprovalsCanBeAnsweredOutOfOrder() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let first = await fixture.installACPApproval(on: fixture.session)
        let (secondLane, secondSession) = try await fixture.makeLane()
        let second = await fixture.installACPApproval(on: secondSession)
        let lanes = [fixture.sessionID, secondLane]

        _ = try await respond(fixture.service, sessionID: secondLane, interactionID: second)
        let (secondPending, firstPendingID) = await AgentSessionActor.run {
            (secondSession.pendingApproval, fixture.session.pendingApproval?.id)
        }
        XCTAssertNil(secondPending)
        XCTAssertEqual(firstPendingID, first)
        let afterSecond = try await wait(fixture.service, sessionIDs: lanes, timeout: 0)
        XCTAssertEqual(afterSecond.objectValue?["interaction_id"]?.stringValue, first.uuidString)
        XCTAssertEqual(
            afterSecond.objectValue?["wait"]?.objectValue?["pending_session_ids"],
            .array([.string(secondLane.uuidString)])
        )

        _ = try await respond(fixture.service, sessionID: fixture.sessionID, interactionID: first)
        let afterBoth = try await wait(fixture.service, sessionIDs: lanes, timeout: 0)
        XCTAssertEqual(afterBoth.objectValue?["wait"]?.objectValue?["result"]?.stringValue, "timed_out")
        XCTAssertNil(afterBoth.objectValue?["interaction_id"])
    }

    // MARK: - Waiting after an answer

    func testSeparateWaitAfterAnswerReturnsTheNextApproval() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let first = await fixture.installACPApproval(on: fixture.session)
        await publishAndJoin(fixture)
        _ = try await respond(fixture.service, sessionID: fixture.sessionID, interactionID: first)

        let (service, parked) = observingWaitEnrollment(fixture.service)
        let nextWait = Task { @MainActor in
            try await service.execute(args: [
                "op": .string("wait"), "session_id": .string(fixture.sessionID.uuidString), "timeout": .int(5)
            ])
        }
        defer { nextWait.cancel() }
        await fulfillment(of: [parked], timeout: 3)
        let second = await fixture.installACPApproval(on: fixture.session)
        let viewModel = fixture.window.agentModeViewModel
        await AgentSessionActor.run {
            viewModel.test_mcp.handleObservedMCPStateChange(for: fixture.session)
        }

        let value = try await nextWait.value
        XCTAssertEqual(value.objectValue?["interaction_id"]?.stringValue, second.uuidString)
    }

    func testRespondWithWaitParksUntilTheNextApproval() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let first = await fixture.installACPApproval(on: fixture.session)
        await publishAndJoin(fixture)

        let (service, parked) = observingWaitEnrollment(fixture.service)
        let answer = Task { @MainActor in
            try await respond(
                service, sessionID: fixture.sessionID, interactionID: first,
                arguments: ["wait": .bool(true), "timeout_seconds": .int(5)]
            )
        }
        defer { answer.cancel() }
        await fulfillment(of: [parked], timeout: 3)
        let pendingDuringWait = await AgentSessionActor.run { fixture.session.pendingApproval }
        XCTAssertNil(pendingDuringWait)
        let second = await fixture.installACPApproval(on: fixture.session)
        let viewModel = fixture.window.agentModeViewModel
        await AgentSessionActor.run {
            viewModel.test_mcp.handleObservedMCPStateChange(for: fixture.session)
        }

        let value = try await answer.value
        XCTAssertEqual(value.objectValue?["status"]?.stringValue, "waiting_for_input")
        XCTAssertEqual(value.objectValue?["interaction_id"]?.stringValue, second.uuidString)
    }

    func testRespondRejectsInvalidWaitTimeoutBeforeApplyingTheAnswer() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }

        for shouldWait in [true, false] {
            await fixture.clearPendingApprovals()
            let approval = await fixture.installACPApproval(on: fixture.session)
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: approval,
                arguments: ["response": .string("accept"), "wait": .bool(shouldWait), "timeout_seconds": .int(-1)],
                expectedMessage: "timeout must be a non-negative number of seconds.",
                label: "wait=\(shouldWait)"
            )
            let currentApprovalID = await AgentSessionActor.run { fixture.session.pendingApproval?.id }
            XCTAssertEqual(currentApprovalID, approval, "wait=\(shouldWait)")
        }
    }

    func testInstructionAnswerWaitsForDeliveryBeforeWaitingAgain() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let session = fixture.session
        let viewModel = fixture.window.agentModeViewModel
        fixture.window.apiSettingsViewModel.isClaudeCodeConnected = true
        let rawCommand = try await viewModel.runtimeCommand(sessionID: fixture.sessionID)
        let command = try XCTUnwrap(rawCommand)
        let instruction = UUID()
        let (attempt, predecessor) = await AgentSessionActor.run { () -> (AgentRunOwnership, UInt64) in
            session.installRunID(UUID())
            let attempt = session.beginRunAttempt(source: "respond-wait-test")
            let predecessor = session.codexDispatchSerialGate.issueTicket()
            return (attempt, predecessor)
        }
        let resumed = Task { @AgentSessionActor in
            try await viewModel.test_linkExecution.waitForInstruction(
                command: command, waitID: instruction, prompt: "Next?", timeoutSeconds: nil
            )
        }
        addTeardownBlock {
            resumed.cancel()
            await AgentSessionActor.run {
                session.codexDispatchSerialGate.finish(predecessor)
                AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
                _ = session.endRunAttempt(ifCurrent: attempt, source: "respond-wait-test")
            }
        }
        try await AsyncTestWait.waitUntil("instruction prompt installed") {
            await AgentSessionActor.run {
                session.instructionWaitID == instruction && session.instructionContinuation != nil
            }
        }

        let text = "review the remaining files"
        var returned = false
        let answer = Task { @MainActor in
            defer { returned = true }
            return try await respond(
                fixture.service, sessionID: fixture.sessionID, interactionID: instruction,
                arguments: ["response": .string(text), "wait": .bool(true), "timeout_seconds": .int(5)]
            )
        }
        defer { answer.cancel() }
        try await AsyncTestWait.waitUntil("answer queued behind its predecessor") {
            if returned { return true }
            return await AgentSessionActor.run {
                session.items.contains { $0.kind == .user && $0.text == text }
            }
        }
        if returned {
            let value = try await answer.value
            return XCTFail("The answer was acknowledged while still queued: \(value)")
        }
        let parkedWaitID = await AgentSessionActor.run { session.instructionWaitID }
        XCTAssertEqual(parkedWaitID, instruction)
        await AgentSessionActor.run {
            session.codexDispatchSerialGate.finish(predecessor)
        }
        let delivered = try await resumed.value
        XCTAssertEqual(delivered.text, text)
        let approval = await fixture.installACPApproval(on: session)
        await AgentSessionActor.run {
            viewModel.test_mcp.handleObservedMCPStateChange(for: session)
        }

        let value = try await answer.value
        XCTAssertEqual(
            value.objectValue?["interaction_id"]?.stringValue, approval.uuidString,
            "The answered prompt must not be reported as the next one"
        )
    }

    func testWaitControlsAreSeparateFromHookConsent() async throws {
        let fixture = try await ControlledApprovalSessionFixture.make()
        addTeardownBlock { @MainActor in await fixture.cleanup() }
        let interactionID = try await fixture.installHookApprovalPrivacySentinels()
        let reviewValue = await AgentSessionActor.run { fixture.session.pendingCodexHookReview }
        let review = try XCTUnwrap(reviewValue)
        let answer: [String: Value] = [
            "response": .string("trust_all"), "wait": .bool(true), "timeout_seconds": .int(5)
        ]
        // The fixture has no gate writer, so an answer whose arguments pass reaches the writer fence.
        let cases: [(String, [String: Value], String)] = [
            ("wait controls", answer, AgentCodexHookReviewResolutionError.staleWriter.localizedDescription),
            (
                "unknown argument", answer.merging(["unexpected": .bool(true)]) { _, new in new },
                "Hook approval received an unsupported top-level argument. No response was applied."
            )
        ]
        for (label, arguments, expectedMessage) in cases {
            await assertInvalidParams(
                service: fixture.service,
                sessionID: fixture.sessionID,
                interactionID: interactionID,
                arguments: arguments,
                expectedMessage: expectedMessage,
                label: label
            )
            let afterReview = await AgentSessionActor.run { fixture.session.pendingCodexHookReview }
            XCTAssertEqual(afterReview, review, label)
        }
    }

    private func respond(
        _ service: AgentRunMCPToolService, sessionID: UUID, interactionID: UUID, arguments: [String: Value] = [:]
    ) async throws -> Value {
        let request: [String: Value] = [
            "op": .string("respond"), "session_id": .string(sessionID.uuidString),
            "interaction_id": .string(interactionID.uuidString), "response": .string("accept")
        ]
        return try await service.execute(args: request.merging(arguments) { _, new in new })
    }

    private func wait(_ service: AgentRunMCPToolService, sessionIDs: [UUID], timeout: Int) async throws -> Value {
        try await service.execute(args: [
            "op": .string("wait"), "session_ids": .array(sessionIDs.map { .string($0.uuidString) }),
            "timeout": .int(timeout)
        ])
    }

    /// Signals once a call has enrolled in a wait, so the next prompt is never raised early.
    private func observingWaitEnrollment(
        _ service: AgentRunMCPToolService
    ) -> (AgentRunMCPToolService, XCTestExpectation) {
        let parked = expectation(description: "wait enrolled")
        var service = service
        service.beginAgentRunWait = { _, _, _ in
            parked.fulfill()
            return nil
        }
        return (service, parked)
    }

    /// Stores the pending prompt first, so a stale stored snapshot could wake a later wait.
    private func publishAndJoin(_ fixture: ControlledApprovalSessionFixture) async {
        let viewModel = fixture.window.agentModeViewModel
        await AgentSessionActor.run {
            viewModel.test_mcp.handleObservedMCPStateChange(for: fixture.session)
        }
        do {
            try await AsyncTestWait.waitUntil("pending approval stored") {
                let registration = await AgentSessionActor.run {
                    viewModel.test_mcp.registration(sessionID: fixture.sessionID)
                }
                guard let registration else { return false }
                return await AgentRunSessionStore.snapshot(for: registration)?.interaction != nil
            }
        } catch {
            XCTFail("Pending approval was not stored: \(error)")
        }
    }

    private func assertInvalidParams(
        service: AgentRunMCPToolService,
        sessionID: UUID,
        interactionID: UUID,
        arguments: [String: Value],
        expectedMessage: String,
        label: String
    ) async {
        var args = arguments
        args["op"] = .string("respond")
        args["session_id"] = .string(sessionID.uuidString)
        args["interaction_id"] = .string(interactionID.uuidString)

        do {
            _ = try await service.execute(args: args)
            XCTFail("Expected invalid params: \(label)")
        } catch let error as MCPError {
            XCTAssertEqual(error.code, -32602, label)
            guard case let .invalidParams(message) = error else {
                return XCTFail("Expected MCPError.invalidParams for \(label), got code \(error.code)")
            }
            XCTAssertEqual(message, expectedMessage, label)
        } catch {
            XCTFail("Expected MCPError.invalidParams for \(label), got \(error)")
        }
    }

    @MainActor
    private final class ControlledApprovalSessionFixture {
        static let privacySentinels = [
            "PROMPT_SENTINEL", "COMMAND_SENTINEL", "CWD_SENTINEL", "REASON_SENTINEL",
            "SCOPE_SENTINEL", "OPTION_SENTINEL", "AMENDMENT_SENTINEL", "ANSWER_SENTINEL",
            "ELICITATION_SENTINEL", "ASSISTANT_SENTINEL", "RESPONSE_SENTINEL", "WORKTREE_SENTINEL"
        ]

        private let context: AgentRunMCPControlledSessionContext
        nonisolated let sessionID: UUID
        nonisolated let session: AgentModeViewModel.TabSession
        nonisolated let windowID: Int

        var window: WindowState {
            context.window
        }

        var service: AgentRunMCPToolService {
            context.service
        }

        private init(context: AgentRunMCPControlledSessionContext) {
            self.context = context
            sessionID = context.sessionID
            session = context.session
            windowID = context.window.windowID
        }

        static func make() async throws -> ControlledApprovalSessionFixture {
            let context = try await AgentRunMCPControlledSessionContext.make(
                workspaceNamePrefix: "Respond Diagnostics",
                workspaceSwitchReason: "agentRunRespondDiagnosticsTests",
                clientName: "agent-run-respond-diagnostics-tests",
                unusedStartRunMessage: "startRun should not be used by respond diagnostics tests"
            )
            await AgentSessionActor.run {
                context.session.runState = .waitingForApproval
            }
            return ControlledApprovalSessionFixture(context: context)
        }

        func currentPendingInteractionID() async -> UUID? {
            await AgentSessionActor.run {
                session.pendingCodexHookReview?.id
                    ?? session.pendingWorktreeMergeReview?.id
                    ?? session.pendingPermissionsRequest?.id
                    ?? session.pendingApproval?.id
            }
        }

        func clearPendingApprovals() async {
            await AgentSessionActor.run {
                session.pendingCodexHookReview = nil
                session.pendingWorktreeMergeReview = nil
                session.pendingPermissionsRequest = nil
                session.clearPendingApprovals()
            }
        }

        @discardableResult
        func installProviderApproval(kind: AgentApprovalKind, privacySentinels: Bool = false) async -> UUID {
            let id = UUID()
            await AgentSessionActor.run {
                session.enqueuePendingApproval(AgentApprovalRequest(
                    id: id,
                    requestID: .codex(.fixture(.int(1))),
                    method: "item/requestApproval",
                    kind: kind,
                    threadID: "thread",
                    turnID: "turn",
                    itemID: "item",
                    reason: privacySentinels ? "REASON_SENTINEL" : nil,
                    command: privacySentinels ? "COMMAND_SENTINEL" : nil,
                    cwd: privacySentinels ? "CWD_SENTINEL" : nil,
                    grantRoot: privacySentinels ? "SCOPE_SENTINEL" : nil,
                    proposedExecpolicyAmendmentJSON: privacySentinels ? "AMENDMENT_SENTINEL" : nil,
                    details: privacySentinels ? [.init(label: "OPTION_SENTINEL", value: "RESPONSE_SENTINEL")] : []
                ))
            }
            return id
        }

        /// Queues an approval that resolves without a live provider controller.
        @discardableResult
        func installACPApproval(on session: AgentModeViewModel.TabSession) async -> UUID {
            let id = UUID()
            await AgentSessionActor.run {
                session.enqueuePendingApproval(AgentApprovalRequest(
                    id: id,
                    requestID: .acp(id.uuidString),
                    method: "session/request_permission",
                    kind: .commandExecution,
                    threadID: "thread",
                    turnID: "turn",
                    itemID: id.uuidString,
                    plainApproveAvailable: true
                ))
                session.runState = .waitingForApproval
            }
            return id
        }

        /// Adds a sibling session. Without a control context its run handle reads as expired.
        func makeLane(controlled: Bool = true) async throws -> (UUID, AgentModeViewModel.TabSession) {
            let viewModel = window.agentModeViewModel
            let workspace = try XCTUnwrap(window.workspaceManager.activeWorkspace)
            let createdTab = await window.promptManager.createBackgroundComposeTab(strategy: .blank)
            let tab = try XCTUnwrap(createdTab)
            let session = await viewModel.ensureSessionReady(tabID: tab.id)
            let sessionID = UUID()
            let binding = await viewModel.test_installPersistentSessionBinding(
                sessionID: sessionID, on: session, compareAndSetInWorkspaceID: workspace.id
            )
            _ = try XCTUnwrap(binding)
            await AgentSessionActor.run {
                session.hasLoadedPersistedState = true
                session.recordRestorationAuthoritative(.persistedPayloadApplied)
                session.markCurrentBindingHydrated()
            }
            if controlled {
                try await viewModel.mcpActivateControlContext(
                    forTabID: tab.id, sessionID: sessionID, originatingConnectionID: nil, startPending: true
                )
            }
            return (sessionID, session)
        }

        func installHookApprovalPrivacySentinels() async throws -> UUID {
            let metadata = try CodexHookMetadata(
                eventName: "PreToolUse",
                source: "project",
                sourcePath: "/private/HOOK_PATH_SENTINEL",
                key: "HOOK_KEY_SENTINEL",
                currentHash: "HOOK_HASH_SENTINEL",
                enabled: true,
                handlerType: "command",
                trustStatus: .untrusted,
                commandOrHandler: "HOOK_COMMAND_SENTINEL"
            )
            let request = AgentCodexHookReviewRequest(
                tabID: session.tabID,
                runAttemptID: nil,
                runID: nil,
                executionCWD: "/private/HOOK_PATH_SENTINEL",
                hooks: [AgentCodexHookReviewHook(metadata: metadata)],
                phase: .writeFailed,
                errorMessage: "HOOK_ERROR_SENTINEL",
                gateGeneration: 1
            )
            await AgentSessionActor.run {
                session.pendingCodexHookReview = request
            }
            return request.id
        }

        @discardableResult
        func installPermissionsRequest() async -> UUID {
            let id = UUID()
            await AgentSessionActor.run {
                session.pendingPermissionsRequest = AgentPermissionsRequest(
                    id: id,
                    receipt: .fixture(.int(2)),
                    method: "item/permissions/requestApproval",
                    threadID: "thread",
                    turnID: "turn",
                    itemID: "item",
                    cwd: "/tmp",
                    permissionsJSON: "{}"
                )
            }
            return id
        }

        @discardableResult
        func installWorktreeMergeReview() async -> UUID {
            let id = UUID()
            let windowID = self.windowID
            let preview = Self.makePreview()
            await AgentSessionActor.run {
                session.pendingWorktreeMergeReview = PendingWorktreeMergeReview(
                    id: id,
                    scope: WorktreeMergeReviewScope(windowID: windowID, tabID: session.tabID),
                    preview: preview
                )
            }
            return id
        }

        func cleanup() async {
            await context.cleanup()
        }

        private static func makePreview() -> GitWorktreeMergePreview {
            let source = GitWorktreeMergeEndpoint(
                worktreeID: "wt_source", repositoryID: "repo", repoKey: "repo", path: "/tmp/source",
                name: "source", branch: "feature", head: "aaaaaaaa", isMain: false
            )
            let target = GitWorktreeMergeEndpoint(
                worktreeID: "wt_target", repositoryID: "repo", repoKey: "repo", path: "/tmp/target",
                name: "target", branch: "main", head: "bbbbbbbb", isMain: true
            )
            let inspection = GitWorktreeMergeInspection(
                source: source,
                target: target,
                mergeBase: "cccccccc",
                sourceHead: source.head,
                targetHead: target.head,
                sourceFingerprint: GitDiffFingerprint(
                    headSHA: source.head, baseRef: "HEAD", statusHash: "source", generatedAt: Date()
                ),
                targetFingerprint: GitDiffFingerprint(
                    headSHA: target.head, baseRef: "HEAD", statusHash: "target", generatedAt: Date()
                ),
                blockers: [],
                conflictPrediction: GitWorktreeMergeConflictPrediction(status: .clean),
                summary: GitWorktreeMergeSummary(commits: 1, files: 1, insertions: 1, deletions: 0),
                visualization: "WORKTREE_SENTINEL"
            )
            return GitWorktreeMergePreview(operationID: "merge", inspection: inspection, artifacts: nil)
        }
    }
}

/// Workspace answers must belong to the displayed request and its presenting window.
@MainActor
final class WorkspaceApprovalResponseBindingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    func testDelayedActionCannotResolveOrRememberApprovalForTheNextRequest() async throws {
        for sameWindow in [false, true] {
            let manager = WorkspaceApprovalManager.shared
            let windowA = makeWindow()
            let windowB = sameWindow ? windowA : makeWindow()
            let requestA = WorkspaceApprovalRequest(
                clientID: "scope-a-\(UUID())", operation: .addFolder, windowID: windowA.windowID
            )
            let requestB = WorkspaceApprovalRequest(
                clientID: "scope-b-\(UUID())", operation: .removeFolder, windowID: windowB.windowID
            )
            defer {
                manager.cancelPending(requestID: requestA.id)
                manager.cancelPending(requestID: requestB.id)
                manager.removeAllAutoApprovals(for: requestA.clientID)
                manager.removeAllAutoApprovals(for: requestB.clientID)
                WindowStatesManager.shared.unregisterWindowState(windowA)
                if !sameWindow { WindowStatesManager.shared.unregisterWindowState(windowB) }
            }
            let pendingA = Task { await manager.requestApproval(for: requestA) }
            try await waitUntilPresented(manager, requestID: requestA.id)
            XCTAssertEqual(manager.presentedTargetWindowID, windowA.windowID)
            // Capture exactly the action A's overlay submits, but hold it until B is active.
            let delayedAction = {
                manager.resolveApproval(
                    requestID: requestA.id, respondingWindowID: windowA.windowID,
                    allow: true, alwaysAllow: true
                )
            }
            let pendingB = Task { await manager.requestApproval(for: requestB) }
            manager.cancelPending(requestID: requestA.id)
            let resultA = await pendingA.value
            XCTAssertFalse(resultA.isApproved)
            try await waitUntilPresented(manager, requestID: requestB.id)
            XCTAssertEqual(manager.presentedTargetWindowID, windowB.windowID)
            delayedAction()
            XCTAssertEqual(manager.pendingRequest?.id, requestB.id, "A stale action must leave B unanswered")
            XCTAssertNil(manager.settings.clientPolicies[requestB.clientID], "A's toggle must not grant B a policy")
            XCTAssertNil(manager.settings.clientPolicies[requestA.clientID])
            manager.resolveApproval(
                requestID: requestB.id, respondingWindowID: windowB.windowID, allow: false
            )
            let resultB = await pendingB.value
            XCTAssertFalse(resultB.isApproved)
        }
    }

    func testWrongWindowAndDuplicateActionsCannotRememberApproval() async throws {
        let manager = WorkspaceApprovalManager.shared
        let window = makeWindow()
        let request = WorkspaceApprovalRequest(
            clientID: "scope-window-\(UUID())", operation: .addFolder, windowID: window.windowID
        )
        defer {
            manager.cancelPending(requestID: request.id)
            manager.removeAllAutoApprovals(for: request.clientID)
            WindowStatesManager.shared.unregisterWindowState(window)
        }
        let pending = Task { await manager.requestApproval(for: request) }
        try await waitUntilPresented(manager, requestID: request.id)
        manager.resolveApproval(
            requestID: request.id, respondingWindowID: window.windowID + 1, allow: true, alwaysAllow: true
        )
        XCTAssertEqual(manager.pendingRequest?.id, request.id)
        XCTAssertNil(manager.settings.clientPolicies[request.clientID])
        manager.resolveApproval(requestID: request.id, respondingWindowID: window.windowID, allow: false)
        manager.resolveApproval(
            requestID: request.id, respondingWindowID: window.windowID, allow: true, alwaysAllow: true
        )
        let result = await pending.value
        XCTAssertFalse(result.isApproved)
        XCTAssertNil(manager.settings.clientPolicies[request.clientID])
    }

    func testMatchingWindowCanRememberOnlyTheDisplayedClientsOperation() async throws {
        let manager = WorkspaceApprovalManager.shared
        let window = makeWindow()
        let request = WorkspaceApprovalRequest(
            clientID: "scope-remember-\(UUID())", operation: .addFolder, windowID: window.windowID
        )
        defer {
            manager.cancelPending(requestID: request.id)
            manager.removeAllAutoApprovals(for: request.clientID)
            WindowStatesManager.shared.unregisterWindowState(window)
        }
        let pending = Task { await manager.requestApproval(for: request) }
        try await waitUntilPresented(manager, requestID: request.id)
        manager.resolveApproval(
            requestID: request.id, respondingWindowID: window.windowID, allow: true, alwaysAllow: true
        )
        let result = await pending.value
        guard case .approved(alwaysAllow: true) = result else {
            return XCTFail("Expected the explicit remembered approval")
        }
        XCTAssertEqual(manager.settings.clientPolicies[request.clientID]?.allowedOperations, [.addFolder])
    }

    private func makeWindow() -> WindowState {
        let settings = GlobalSettingsStore.shared
        let previous = settings.mcpAutoStart()
        settings.setMCPAutoStart(false, commit: false)
        defer { settings.setMCPAutoStart(previous, commit: false) }
        let window = WindowState()
        WindowStatesManager.shared.registerWindowState(window)
        return window
    }

    private func waitUntilPresented(_ manager: WorkspaceApprovalManager, requestID: UUID) async throws {
        let presented = expectation(description: "Request presented")
        let observation = manager.$pendingRequest
            .first { $0?.id == requestID }
            .sink { _ in presented.fulfill() }
        defer { observation.cancel() }
        await fulfillment(of: [presented], timeout: 5)
        XCTAssertEqual(manager.pendingRequest?.id, requestID)
    }
}
