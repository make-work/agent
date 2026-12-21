import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

@MainActor
final class AgentQuietCheckInLifecycleTests: XCTestCase {
    private func fixture(_ agent: AgentProviderKind = .claudeCode) -> (AgentSessionLinkRunnerHarness, AgentTabSession, AgentRunOwnership, UUID) {
        let harness = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
        let session = harness.makeSession(agent: agent)
        let runID = UUID()
        session.runLifecycle.installRunID(runID)
        session.runState = .running
        let owner = session.beginRunAttempt(source: "quiet-replay")
        // Test-only physical origin. Production marking deliberately does not arrive until C3.
        session.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
        return (harness, session, owner, runID)
    }

    @discardableResult
    private func commit(
        _ harness: AgentSessionLinkRunnerHarness,
        _ session: AgentTabSession,
        _ owner: AgentRunOwnership,
        normal: Bool = true,
        successor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = nil,
        prepare: @escaping () -> Void = {}
    ) async -> AgentRunTerminalCommitRevision? {
        await AgentRunTerminalCommitBarrier().commit(.init(
            binding: harness.hooks.bindTerminalSession(session), ownership: owner, expectedRunID: session.runID,
            terminalState: .completed, source: "quiet-replay", attachmentDisposition: .deleteFiles,
            finalizeNonCodexUsage: false, supportsFollowUp: true, providerSuccessor: successor,
            notifyTurnComplete: true, classifiesQuietCheckIn: normal,
            prepareProviderState: { prepare()
                return nil
            }
        ))
    }

    func testUndeclaredBarrierSealsOrdinaryBeforeTeardownWithoutSuppressingNotification() async {
        let (h, s, owner, _) = fixture()
        var completed = 0
        h.onTurnComplete = { completed += 1 }
        var preparingFacts: AgentRunQuietFacts?
        var idleFacts: AgentRunQuietFacts?
        var teardownFacts: AgentRunQuietFacts?
        s.onRunStateChanged = { session in idleFacts = session.quietRunFacts(capturedState: session.runState) }
        s.installRunAttemptTerminalResources(ownership: owner) { _ in
            teardownFacts = s.quietLedger.facts
            return nil
        }
        let revision = await commit(h, s, owner, prepare: { preparingFacts = s.quietRunFacts(capturedState: .running) })
        XCTAssertNotNil(revision)
        XCTAssertEqual(preparingFacts, .zero)
        XCTAssertEqual(idleFacts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertEqual(teardownFacts, idleFacts)
        XCTAssertEqual(completed, 1)
        XCTAssertNil(s.activeRunOwnership)
        XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
        XCTAssertFalse(s.endRunAttempt(ifCurrent: owner, source: "duplicate"))
        XCTAssertEqual(s.quietLedger.facts, idleFacts)
    }

    func testSecondBarrierGuardRejectsOwnerLostDuringFinalization() async {
        let (h, s, owner, _) = fixture()
        var item = AgentChatItem.assistant("[ack]")
        item.isStreaming = true
        s.appendItem(item)
        s.onSourceItemsChanged = { session, _ in _ = session.endCurrentRunAttempt(source: "finalization-owner-loss") }
        let result = await commit(h, s, owner)
        XCTAssertNil(result)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
    }

    func testDefaultFalseAndBothSuccessorKindsRemainOrdinary() async {
        for variant in 0 ..< 3 {
            let (h, s, owner, _) = fixture()
            if variant == 1 { s.pendingInstructions.append(AgentRunPendingInstruction(providerText: "follow up", localDraftText: "follow up")) }
            let successor: AgentRunTerminalCommitBarrier.ProviderSuccessor? = variant == 2
                ? .init(id: UUID(), transitionKind: .relatedFollowUp, consumeAfterPublication: { _, _ in true }) : nil
            _ = await commit(h, s, owner, normal: variant != 0, successor: successor)
            XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
            XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
        }
    }

    func testBothAcceptedProgressAPIsLatchAndStaleSignalsDoNot() async throws {
        for acceptedAPI in [false, true] {
            let (h, s, owner, _) = fixture()
            let stale = AgentRunOwnership(binding: owner.binding)
            _ = s.recordRunProgress(ownership: stale, kind: .toolActivity, stage: .running)
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            if acceptedAPI {
                let live = try XCTUnwrap(s.runLifecycle.liveness)
                _ = s.acceptRunProgress(.init(
                    ownership: owner,
                    sequence: live.lastAcceptedSequence + 1,
                    timestampUptimeNanoseconds: live.lastSignalUptimeNanoseconds + 1,
                    kind: .interaction,
                    stage: .waitingForInteraction,
                    retryIntent: .none
                ))
            } else {
                _ = s.recordRunProgress(ownership: owner, kind: .toolActivity, stage: .running)
            }
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner))
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        }
    }

    func testCentralEndMissingBeginAbandonAndBindingRetirementUseExistingAuthority() {
        let (_, s, first, _) = fixture()
        let next = s.beginRunAttempt(source: "abandon")
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        XCTAssertFalse(s.endRunAttempt(ifCurrent: first, source: "stale"))
        s.quietLedger = AgentRunQuietLedger() // Simulates a missing begin hook, not restoration.
        XCTAssertTrue(s.endRunAttempt(ifCurrent: next, source: "known-untracked-end"))
        XCTAssertFalse(s.endCurrentRunAttempt(source: "duplicate"))
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        let old = s.beginRunAttempt(source: "old-binding")
        _ = s.beginPersistentBindingTransition()
        XCTAssertTrue(s.endRunAttempt(ifCurrent: old, source: "retired-binding"))
        XCTAssertEqual(s.quietLedger.facts, .zero, "Retired old ownership cannot advance the replacement source")
    }

    func testAcceptedPreSealTaskCannotBecomeQuietAfterWithdrawalAndPostSealCannotReopen() async {
        for managed in [false, true] {
            let (h, s, owner, _) = fixture()
            let attribution = managed ? AgentCrossSessionAttribution(sourceSessionID: UUID(), sourceName: "Observer", linkID: UUID()) : nil
            s.appendItem(.user("task", crossSessionAttribution: attribution))
            _ = s.removeItem(at: 0)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
            let sealed = s.quietLedger.facts
            s.noteAcceptedTaskInput()
            XCTAssertEqual(s.quietLedger.facts, sealed)
        }
        let (h, s, owner, _) = fixture()
        _ = await commit(h, s, owner)
        let hidden = s.quietLedger.hiddenSourceIDs
        s.appendItem(.user("later task"))
        XCTAssertEqual(s.quietLedger.hiddenSourceIDs, hidden)
        let successor = s.beginRunAttempt(source: "accepted-successor")
        XCTAssertTrue(s.endRunAttempt(ifCurrent: successor, source: "ordinary-successor"))
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testFinalizationPreservesIdentityWhileOpaqueRangeChangesAndUndeclaredRowsStayOrdinary() async {
        for variant in 0 ..< 5 {
            let (h, s, owner, _) = fixture()
            var row = AgentChatItem.assistant("[ack]")
            row.isStreaming = true
            s.appendItem(row)
            switch variant {
            case 0: h.host.streamRuntime.finalizeStreamingItems(in: s)
            case 1: s.setItemsSilentlyForRetentionCompaction(s.items)
            case 2: s.replaceItem(at: 0, with: .assistant("[ack]", sequenceIndex: 0))
            case 3: s.setItemsSilently(s.items, reason: .persistedSessionHydration)
            default: _ = s.removeItem(at: 0)
            }
            if variant == 0 {
                XCTAssertEqual(s.items.first?.id, row.id)
                XCTAssertEqual(s.items.first?.isStreaming, false)
                XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            } else {
                XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Opaque range mutation cannot qualify")
            }
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, "No declaration: final text is never authority")
        }
    }

    private func antigravityReplayProvider() -> AgentSessionLinkCapturingACPProvider {
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: "/usr/bin/false")
        provider.usesDefaultNormalizer = true
        return provider
    }

    func testAntigravityRawToolUpdatesRequireTypedEvidence() async throws {
        let provider = antigravityReplayProvider()
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let rawStart: [String: Any] = [
            "sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "mcp_RepoPromptCE_self_noop",
            "status": "in_progress", "rawInput": ["toolSummary": "Close routine wake"]
        ]
        let rawSuccess = rawStart.merging([
            "sessionUpdate": "tool_call_update", "status": "completed", "rawOutput": #"{"result":"done"}"#
        ]) { _, new in new }
        let inputs: [(String, [String: Any])] = [
            ("session", rawStart), ("session", rawSuccess),
            ("session", rawStart.merging(["sessionUpdate": "tool_call_update", "status": "pending"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "tool_call_update"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "invalid"]) { _, new in new }),
            ("session", rawStart.merging(["sessionUpdate": "config_option_update"]) { _, new in new }),
            ("session", rawStart.merging(["name": "self_noop"]) { _, new in new }),
            ("session", rawStart.merging(["toolCallId": ""]) { _, new in new }),
            ("session", rawStart.merging(["rawInput": ["unexpected": "argument"]]) { _, new in new }),
            ("session", rawSuccess.merging(["status": "failed"]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": "{}"]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": "```json\n{\"result\":\"done\"}\n``` "]) { _, new in new }),
            ("session", rawSuccess.merging(["rawOutput": #"{"result":"done","extra":"unexpected"}"#]) { _, new in new }),
            ("session", rawSuccess.merging(["isError": true]) { _, new in new }),
            ("foreign", rawStart)
        ]
        for (index, entry) in inputs.enumerated() {
            let (sessionID, update) = entry
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": sessionID, "update": update])], sessionID: "session", loadReplay: false
            )
            let evidence = events.compactMap { event -> AIStreamResult.AntigravityToolEvidence? in
                guard case let .stream(result) = event else { return nil }
                return result.antigravityToolEvidence
            }
            XCTAssertEqual(evidence.count, 1, "\(update)")
            XCTAssertEqual(evidence.first == .rejected, index >= 4, "\(update)")
        }
    }

    func testAntigravityOnlyAttributedSessionInfoStatusIsNeutral() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let variants: [(String?, Bool, Bool)] = [("current", false, true), ("foreign", false, false), (nil, false, false), ("current", true, false)]
        for (sessionID, hasToolID, neutral) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update: [String: Any] = ["sessionUpdate": "session_info_update", "title": "Routine check-in"]
            if hasToolID {
                update["toolCallId"] = "unexpected-tool"
            }
            var params: [String: Any] = ["update": update]
            if let sessionID {
                params["sessionId"] = sessionID
            }
            let events = await controller.test_replayQuietNotifications(
                [("session/update", params)], sessionID: "current", loadReplay: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            for event in events {
                guard case let .stream(result) = event else { continue }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), !neutral)
        }
    }

    func testAntigravityBufferedTitleBeforePromptRequiresCompleteAttribution() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        for variant in ["title", "foreign", "missing", "malformed", "tool"] {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update: [String: Any] = ["sessionUpdate": "session_info_update", "title": "Routine check-in"]
            if variant == "malformed" { update["updatedAt"] = 42 }
            if variant == "tool" { update["toolCallId"] = "unexpected" }
            var params: [String: Any] = ["update": update]
            if variant != "missing" { params["sessionId"] = variant == "foreign" ? "other" : "restored" }
            let events = await controller.test_replayQuietNotifications(
                [("session/update", params)], sessionID: "restored", loadReplay: false, activePrompt: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            var sawTitle = false
            for event in events {
                guard case let .stream(result) = event else { continue }
                if result.type == "status" { sawTitle = true }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertTrue(sawTitle, variant)
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), variant != "title", variant)
        }
    }

    func testAntigravityLegacyUsageRequiresValidCountsAndClosedCost() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let valid: [String: Any] = ["amount": 0.25, "currency": "USD"]
        let variants: [([String: Any], Bool)] = [
            (["used": 0, "size": 1024, "cost": valid], true),
            (["used": -1], false), (["size": true], false), (["used": 1.0], false),
            (["cost": 0.25], false), (["cost": NSNull()], false),
            (["cost": valid.merging(["toolCallId": "x"]) { _, new in new }], false),
            (["cost": ["amount": true, "currency": "USD"]], false),
            (["cost": ["amount": -1, "currency": "USD"]], false),
            (["cost": ["amount": Double.infinity, "currency": "USD"]], false),
            (["cost": ["amount": 0, "currency": " "]], false)
        ]
        for (fields, neutral) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update = fields
            update["sessionUpdate"] = "usage_update"
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            XCTAssertEqual(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence == .rejectedUsage
            }, !neutral, "\(fields)")
        }
    }

    func testAntigravityUsageMetadataVetoIsClosedAndFirstReasonWins() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let counts: [String: Any] = ["inputTokens": 22233, "outputTokens": 35, "cachedReadTokens": 0, "cachedWriteTokens": 0, "thoughtTokens": 29, "totalTokens": 22268]
        func usage(_ metadata: [String: Any]) -> [String: Any] {
            ["sessionUpdate": "usage_update", "used": 22268, "size": 1_048_576, "_meta": metadata]
        }
        func modified(_ key: String, _ value: Any?) -> [String: Any] {
            var copy = counts
            copy[key] = value
            return usage(["antigravity": ["turnUsage": copy]])
        }
        let valid = usage(["antigravity": ["turnUsage": counts]])
        let invalid = [
            valid.merging(["content": "unexpected"]) { _, new in new },
            valid.merging(["cost": 0]) { _, new in new },
            valid.merging(["used": true]) { _, new in new },
            valid.merging(["size": 1.5]) { _, new in new },
            valid.merging(["_meta": NSNull()]) { _, new in new },
            usage(["antigravity": ["turnUsage": counts], "future": 1]),
            usage(["antigravity": ["turnUsage": counts, "toolCallId": "x"]]),
            modified("rawInput", 0), modified("inputTokens", nil), modified("inputTokens", true),
            modified("inputTokens", 1.0), modified("inputTokens", 1.5), modified("inputTokens", -1), modified("inputTokens", "1")
        ]
        let tool: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": "call", "name": "read_file", "status": "in_progress"]
        for (index, update) in ([valid] + invalid + [tool]).enumerated() {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            let (_, session, owner, _) = fixture(.antigravity)
            for case let .stream(result) in events {
                session.noteAcceptedStream(result, owner: owner)
            }
            if index == 0 {
                XCTAssertFalse(session.quietLedger.hasOrdinaryOccurrence(owner: owner))
                continue
            }
            XCTAssertTrue(session.quietLedger.hasOrdinaryOccurrence(owner: owner))
            session.noteAcceptedTaskInput()
            XCTAssertEqual(session.quietLedger.firstVeto(owner: owner), update["_meta"] == nil ? .tool : .rejectedUsage)
        }
    }

    func testAntigravityRawUpdatesCannotHideDiscardedContent() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let token: [String: Any] = ["type": "text", "text": "[rp:noop]"]
        let variants: [(String, [String: Any])] = [
            ("mixed content", ["sessionUpdate": "agent_message_chunk", "content": [token, ["type": "image"]]]),
            ("unsupported sibling", ["sessionUpdate": "agent_message_chunk", "content": token, "otherContent": ["type": "image"]]),
            ("plan", ["sessionUpdate": "plan", "entries": []]),
            ("user echo", ["sessionUpdate": "user_message_chunk", "content": token]),
            ("unknown kind", ["sessionUpdate": "future_update"]),
            ("malformed config", ["sessionUpdate": "config_option_update", "configOptions": "invalid"]),
            ("active mode update", ["sessionUpdate": "current_mode_update", "currentModeId": "default"])
        ]
        for (label, update) in variants {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": "current", "update": update])], sessionID: "current", loadReplay: false
            )
            XCTAssertTrue(events.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.type == "event"
            }, label)
        }
    }

    private func release(_ f: AgentSelfNoopTests.Fixture, controller: ACPAgentSessionController) throws {
        f.session.acpController = controller
        try f.session.quietLedger.bindACPCatalogRoute(
            owner: f.owner, wakeID: f.wakeID, runID: XCTUnwrap(f.session.runID),
            endpoint: f.endpoint, connectionID: XCTUnwrap(f.context.metadata.connectionID)
        )
    }

    private func deliverHost(
        _ f: AgentSelfNoopTests.Fixture, runner: ACPIntegratedAgentModeRunner, fault: String = "",
        mailboxBeforeBody: Bool = false, preVetoed: Bool = false,
        beforeMailbox: () async -> Void = {}
    ) async throws {
        let host = f.context.invocationID
        let context = ToolInvocationContext.trustedLocal(toolName: "self_noop", metadata: .init(
            connectionID: fault == "connection" ? UUID() : f.context.metadata.connectionID,
            clientName: "fixture", windowID: f.endpoint.windowID, invocationID: host
        ))
        if mailboxBeforeBody {
            // Alternate callback order: tracker delivers queued request and tool call before body enters.
            await beforeMailbox()
            f.session.quietLedger.observeACPRequest(owner: f.owner, kind: .provisionalEmptySelfNoop)
            MCPInvocationContextBridge.currentTaskLocal.withValue(context) {
                runner.testHandleTrackerToolCall(invocationID: host, toolName: "self_noop", args: [:], session: f.session)
            }
            let output = try await ToolOutputFormatter.rawJSONString(f.body())
            XCTAssertEqual(f.session.quietLedger.acceptedDeclarationInvocationID(owner: f.owner), preVetoed ? nil : host)
            if fault != "missing-result" {
                MCPInvocationContextBridge.currentTaskLocal.withValue(context) {
                    runner.testHandleTrackerToolResult(
                        invocationID: host, toolName: "self_noop", args: [:],
                        resultJSON: fault == "conflict" ? "{}" : output, isError: fault == "host-error", session: f.session
                    )
                }
            }
            return
        }
        // The raw request and call share a FIFO. Body entry is not in that FIFO.
        let output = try await ToolOutputFormatter.rawJSONString(f.body())
        XCTAssertEqual(f.session.quietLedger.acceptedDeclarationInvocationID(owner: f.owner), preVetoed ? nil : host)
        await beforeMailbox()
        f.session.quietLedger.observeACPRequest(owner: f.owner, kind: .provisionalEmptySelfNoop)
        MCPInvocationContextBridge.currentTaskLocal.withValue(context) {
            runner.testHandleTrackerToolCall(invocationID: host, toolName: "self_noop", args: [:], session: f.session)
            if fault != "missing-result" {
                runner.testHandleTrackerToolResult(
                    invocationID: host, toolName: "self_noop", args: [:],
                    resultJSON: fault == "conflict" ? "{}" : output, isError: fault == "host-error", session: f.session
                )
            }
        }
    }

    private var accountedOutputs: [String?] = []

    func testAntigravityOneIndexedDeclarationThroughRunnerAndBarrier() async throws {
        let variants = [
            "native-first", "host-first", "mailbox-before-body", "without-output", "missing-result", "connection", "conflict", "host-error",
            "failed", "regression", "unproved", "refusal", "controller", "tracker", "busy", "provider", "progress",
            "first-drain", "second-drain", "retired", "intact", "changed", "sanitized",
            "reply", "closing-whitespace", "closing-whitespace-buffered", "leading-reply",
            "host-first-leading-whitespace", "host-first-leading-reply", " ", "\t\r\n", "\u{00A0}", "\u{200B}"
        ]
        for variant in variants {
            accountedOutputs = []
            let output = ToolOutputFormatter.rawJSONString(AgentSelfNoopTool.acknowledgement)
            let f = try AgentSelfNoopTests.Fixture(ordinaryRows: [
                .user("Older request"), .assistant("Older answer"), .user("Current request"),
                .toolResult(name: "self_noop", invocationID: UUID(), resultJSON: output, isError: false),
                .assistant("Current answer")
            ], agent: .antigravity)
            let session = f.session
            let prior = try XCTUnwrap(session.items.first { $0.toolName == "self_noop" })
            let harness = AgentSessionLinkRunnerHarness(
                headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
                sessionLinkHost: f.window.agentModeViewModel
            )
            let noOp = AgentToolTrackingHooks.noOp
            let hooks = AgentToolTrackingHooks(
                flushPendingAssistantDelta: noOp.flushPendingAssistantDelta, endActiveAssistantSegment: noOp.endActiveAssistantSegment,
                endActiveReasoningSegment: noOp.endActiveReasoningSegment, sealAssistantBoundary: noOp.sealAssistantBoundary,
                requestUIRefresh: noOp.requestUIRefresh, scheduleSave: noOp.scheduleSave, addToolInputTokens: noOp.addToolInputTokens,
                addToolOutputTokens: { [weak self] payload, _ in self?.accountedOutputs.append(payload) }
            )
            var drained = true
            let runner = ACPIntegratedAgentModeRunner(
                hooks: harness.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
                toolTrackingHooks: hooks, antigravityHostIsDrained: { _ in drained }
            )
            let runID = try XCTUnwrap(session.runID)
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            try release(f, controller: controller)
            let placement = session.reserveHostMarkerPlacement()
            let quiet = ["native-first", "host-first", "mailbox-before-body", "without-output", "intact", "sanitized", "reply", "closing-whitespace", "closing-whitespace-buffered"].contains(variant)
            let leadingWhitespace = [" ", "\t\r\n", "\u{00A0}", "\u{200B}"].contains(variant)
            let preVetoed = variant == "leading-reply" || leadingWhitespace
            let hostFirst = variant != "native-first" && variant != "without-output"
            try await runner.testSettleQuietReplay(session: session, runID: runID, owner: f.owner, controller: controller) {
                XCTAssertNotNil(session.quietDisplayCandidate, variant)
                let stream = f.window.agentModeViewModel.runtimeSessionStore.stream
                if variant == "leading-reply" {
                    let leading = "Before noop."
                    session.noteAcceptedStream(.init(type: "content", text: leading), owner: f.owner)
                    stream.enqueueAssistantDelta(leading, session: session)
                    stream.flushPendingAssistantDelta(session)
                    stream.endActiveAssistantSegment(session)
                    XCTAssertEqual(session.quietLedger.firstVeto(owner: f.owner), .assistantText)
                } else if leadingWhitespace {
                    stream.enqueueAssistantDelta(variant, session: session)
                    stream.flushPendingAssistantDelta(session)
                    XCTAssertEqual(session.quietLedger.firstVeto(owner: f.owner), .discardedDelta)
                }
                if hostFirst { try await deliverHost(f, runner: runner, fault: variant, mailboxBeforeBody: variant == "mailbox-before-body", preVetoed: preVetoed) }
                if variant == "host-first-leading-whitespace" {
                    stream.enqueueAssistantDelta(" ", session: session)
                    stream.flushPendingAssistantDelta(session)
                    XCTAssertEqual(session.quietLedger.firstVeto(owner: f.owner), .discardedDelta)
                } else if variant == "host-first-leading-reply" {
                    let leading = "Before native tool."
                    session.noteAcceptedStream(.init(type: "content", text: leading), owner: f.owner)
                    stream.enqueueAssistantDelta(leading, session: session)
                    stream.flushPendingAssistantDelta(session)
                    stream.endActiveAssistantSegment(session)
                    XCTAssertEqual(session.quietLedger.firstVeto(owner: f.owner), .assistantText)
                }
                let start: [String: Any] = [
                    "sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "mcp_RepoPromptCE_self_noop",
                    "status": variant == "regression" ? "in_progress" : "pending", "rawInput": ["toolSummary": "Close routine wake"]
                ]
                let progress: [String: Any] = [
                    "sessionUpdate": "tool_call_update", "toolCallId": "call_7",
                    "status": variant == "regression" ? "pending" : "in_progress"
                ]
                var done = progress
                done["status"] = variant == "failed" ? "failed" : "completed"
                if variant != "without-output" { done["rawOutput"] = output }
                let events = await controller.test_replayQuietNotifications(
                    [start, progress, done].map { ("session/update", ["sessionId": "live", "update": $0]) },
                    sessionID: "live", loadReplay: false
                )
                var native: UUID?
                for case let .stream(result) in events {
                    if result.type == "tool_call" { native = result.toolInvocationID }
                    session.noteAcceptedStream(result, owner: f.owner)
                    if let tool = AgentToolStreamEvent.from(result) {
                        XCTAssertTrue(runner.handleToolStreamEvent(tool, session: session), variant)
                    }
                }
                if !hostFirst { try await deliverHost(f, runner: runner, preVetoed: preVetoed) }
                let id = try XCTUnwrap(native)
                let index = try XCTUnwrap(session.indexedToolItemIndices(invocationID: id).last)
                let declaration = session.items[index]
                XCTAssertNotEqual(id, f.context.invocationID)
                XCTAssertEqual(declaration.sequenceIndex, placement.sequenceIndex + (variant == "leading-reply" ? 2 : 1))
                if quiet {
                    XCTAssertEqual(session.quietLedger.acpRow(owner: f.owner)?.id, declaration.id)
                    XCTAssertEqual(accountedOutputs, [output], variant)
                }
                if ["intact", "changed", "sanitized"].contains(variant) {
                    var retained = session.items
                    if variant == "changed" { retained[index].text += " changed" }
                    if variant == "sanitized" {
                        let summary = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: declaration))
                        retained[index].text = summary.text
                        retained[index].toolResultJSON = summary.resultJSON
                    }
                    retained.removeFirst(2)
                    session.setItemsSilentlyForRetentionCompaction(retained)
                    XCTAssertEqual(session.quietDisplayCandidate != nil, variant != "changed", variant)
                }
                let acceptedAt = declaration.timestamp.addingTimeInterval(1)
                XCTAssertTrue(session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: acceptedAt, sequenceIndex: placement.sequenceIndex), placement: placement
                ))
                XCTAssertEqual(session.items.first { $0.id == f.wakeID }?.timestamp, acceptedAt)
                if variant != "host-first-leading-reply" {
                    XCTAssertEqual(session.items.last?.timestamp, declaration.timestamp)
                }
                switch variant {
                case "reply":
                    let reply = "No action needed."
                    session.noteAcceptedStream(.init(type: "content", text: reply), owner: f.owner)
                    stream.enqueueAssistantDelta(reply, session: session)
                    stream.flushPendingAssistantDelta(session)
                    stream.endActiveAssistantSegment(session)
                case "closing-whitespace":
                    session.noteAcceptedStream(.init(type: "content", text: "\n"), owner: f.owner)
                    stream.enqueueAssistantDelta("\n", session: session)
                    stream.flushPendingAssistantDelta(session)
                    XCTAssertEqual(session.items.last?.id, declaration.id)
                    XCTAssertNil(session.quietLedger.firstVeto(owner: f.owner))
                case "closing-whitespace-buffered":
                    session.noteAcceptedStream(.init(type: "content", text: "\n"), owner: f.owner)
                    stream.enqueueAssistantDelta("\n", session: session)
                    XCTAssertNil(session.quietLedger.firstVeto(owner: f.owner))
                case "refusal":
                    let revision = session.sourceItemsRevision
                    var released = false
                    let previous = session.onQuietDisplayMaskChanged
                    session.onQuietDisplayMaskChanged = { current in
                        released = current.quietDisplayCandidate == nil
                        previous?(current)
                    }
                    XCTAssertNotNil(session.quietDisplayCandidate)
                    session.quietLedger.observeACPRequest(owner: f.owner, kind: .other)
                    session.onQuietDisplayMaskChanged = previous
                    XCTAssertTrue(released)
                    XCTAssertEqual(session.sourceItemsRevision, revision)
                case "unproved": session.noteAcceptedStream(.init(type: "tool_call", text: nil), owner: f.owner)
                case "progress": _ = session.recordRunProgress(ownership: f.owner, kind: .toolActivity, stage: .running)
                case "busy": drained = false
                case "retired":
                    await controller.shutdown()
                    XCTAssertEqual(controller.antigravityToolInventory, .uncertain)
                case "controller":
                    session.acpController = nil
                    session.acpController = controller
                case "tracker": await runner.startToolTracking(for: session, runID: runID, clientNameHint: "antigravity")
                case "provider":
                    session.selectedAgent = .claudeCode
                    session.selectedAgent = .antigravity
                default: break
                }
                var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: "end_turn")
                stop.antigravityQuietEvidence = .idleStartEndTurn
                session.noteAcceptedStream(stop, owner: f.owner)
                XCTAssertEqual(session.quietDisplayCandidate != nil, quiet || ["busy", "missing-result", "retired", "first-drain", "second-drain"].contains(variant), variant)
                if variant == "first-drain" || variant == "second-drain" {
                    let tracker = try XCTUnwrap(runner.toolTrackingState.tracker(for: session.tabID, ownership: f.owner, runID: runID))
                    let interrupt = {
                        tracker.enqueueEventDeliveryBarrierForTesting {
                            await MainActor.run {
                                session.acpController = nil
                                session.acpController = controller
                            }
                        }
                    }
                    if variant == "first-drain" { interrupt() }
                    else { runner.onACPSteeringTerminalCut = { _, _, _, _ in interrupt() } }
                }
            }
            XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: quiet ? 0 : 1), variant)
            XCTAssertEqual(session.items.first { $0.id == prior.id }, prior)
            let rows = session.items.filter { $0.sequenceIndex >= placement.sequenceIndex }
            XCTAssertEqual(rows.first?.id, f.wakeID)
            XCTAssertEqual(rows.count(where: { $0.toolName == "self_noop" }), 1, variant)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, variant)
            if variant == "reply" || variant == "leading-reply" || variant == "host-first-leading-reply" {
                f.window.agentModeViewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
                let local = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
                if variant == "reply" {
                    XCTAssertFalse(local.workingRows.contains { $0.id == f.wakeID })
                    XCTAssertFalse(local.workingRows.contains { $0.text == "No action needed." })
                    XCTAssertTrue(session.items.contains { $0.kind == .assistant && $0.text == "No action needed." && $0.quietCheckInWakeID == f.wakeID })
                    XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Current answer")
                } else {
                    let expected = variant == "leading-reply" ? "Before noop." : "Before native tool."
                    XCTAssertTrue(local.workingRows.contains { $0.id == f.wakeID })
                    XCTAssertTrue(local.workingRows.contains { $0.text == expected })
                    XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), expected)
                }
            }
        }
    }

    func testRestoredAntigravityControllerCertifiesTwoConsecutiveRoutineWakes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuietACP-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        try #"""
        #!/usr/bin/python3
        import json, sys
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "restored", "update": {"sessionUpdate": kind, **fields}})
        turn = 0
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            id = request["id"]
            method = request.get("method")
            if method == "initialize":
                send(id=id, result={"agentCapabilities": {"loadSession": True}})
            elif method == "session/load":
                update("tool_call", toolCallId="historical", status="in_progress")
                update("tool_call_update", toolCallId="historical", status="completed")
                send(id=id, result={})
            elif method == "session/prompt":
                turn += 1
                # Synthetic declaration around the version-labelled command, title and usage fixture.
                usage = dict(inputTokens=22233, outputTokens=35, cachedReadTokens=0,
                             cachedWriteTokens=0, thoughtTokens=29, totalTokens=22268)
                update("available_commands_update", availableCommands=[
                    dict(name=f"command-{i}", description="Command") for i in range(173)])
                update("usage_update", used=0, size=1048576)
                update("session_info_update", title="Routine check-in")
                if turn == 2:
                    update("available_commands_update", availableCommands=[dict(name="search", description="Search", input={"hint": "term"})])
                    update("config_option_update", configOptions=[])
                    update("agent_thought_chunk", content={"type": "text", "text": "Checking"}, messageId="step-0")
                if turn == 3:
                    update("agent_message_chunk", content={"type": "text", "text": "Work completed"}, messageId="step-1")
                update("tool_call", toolCallId=f"native-{turn}", status="pending", name="mcp_RepoPromptCE_self_noop", rawInput={})
                update("tool_call_update", toolCallId=f"native-{turn}", status="in_progress")
                update("tool_call_update", toolCallId=f"native-{turn}", status="completed")
                if turn == 2:
                    update("agent_message_chunk", content={"type": "text", "text": "All clear."}, messageId="step-2")
                update("usage_update", used=22268, size=1048576, _meta={"antigravity": {"turnUsage": usage}})
                send(id=id, result={"stopReason": "end_turn", "usage": usage})
            else:
                send(id=id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: script.path, environment: ["ACP_LOAD": "1"])
        provider.usesDefaultNormalizer = true
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, allowsProviderProcessLaunchForTesting: true)
        addTeardownBlock { await controller.shutdown() }
        _ = try await controller.bootstrap()
        let f = try AgentSelfNoopTests.Fixture(routine: false, agent: .antigravity)
        let runner = f.window.agentModeViewModel.runService.testACPRunner
        let ordinaryTurn = try XCTUnwrap(f.session.transcript.turns.last)
        let initialCompletedAt = try XCTUnwrap(f.session.quietLedger.baseline(owner: f.owner)?.local.completedAt)
        var previousWakeIDs: Set<UUID> = []
        for wake in 1 ... 3 {
            if wake > 1 {
                try f.beginNextAttempt()
                let prepared = await controller.prepareForNextTurn()
                XCTAssertTrue(prepared)
            }
            let owner = f.owner
            let revision = f.session.sourceItemsRevision
            let baseline = try XCTUnwrap(f.session.quietLedger.baseline(owner: owner))
            XCTAssertEqual(baseline.turnID, ordinaryTurn.id)
            XCTAssertEqual(baseline.sourceRevision, revision)
            XCTAssertEqual(baseline.local.completedAt, initialCompletedAt)
            f.session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: f.wakeID, routineQuietCheckIn: true, alreadyAcquired: false, sourceRevision: revision)
            try release(f, controller: controller)
            let placement = f.session.reserveHostMarkerPlacement()
            let events = await controller.currentEventsStream()
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "[lane-update]"), acknowledgeBeforeTerminal: {
                XCTAssertTrue(f.session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex),
                    placement: placement
                ))
            })
            var streamed: [NormalizedAgentRuntimeEvent] = []
            for await event in events {
                streamed.append(event)
                if case .terminal = event {
                    break
                }
            }
            XCTAssertTrue(streamed.contains { event in
                guard case let .stream(result) = event else { return false }
                return result.antigravityQuietEvidence == .idleStartEndTurn
            })
            let runID = try XCTUnwrap(f.session.runID)
            let existingSourceCallback = f.session.onSourceItemsChanged
            var observedSeal = false
            var eligible: Bool?
            f.session.test_observeQuietSealEligibility = { eligible = $0 }
            f.session.onSourceItemsChanged = { session, mutation in
                existingSourceCallback?(session, mutation)
                if case .metadataRange = mutation,
                   session.items.contains(where: { $0.quietCheckInWakeID == f.wakeID })
                {
                    observedSeal = true
                    XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: UInt64(wake), ordinaryThrough: 0))
                    XCTAssertFalse(f.window.agentModeViewModel.prepareQuietTranscriptDisplay())
                }
            }
            XCTAssertNotNil(f.session.quietDisplayCandidate)
            try await runner.testSettleQuietReplay(session: f.session, runID: runID, owner: owner, controller: controller) {
                if wake == 3 {
                    await runner.testConsumeQuietEvents(streamed, session: f.session, runID: runID, owner: owner)
                    XCTAssertEqual(f.session.quietLedger.firstVeto(owner: owner), .assistantText)
                    try await deliverHost(f, runner: runner, preVetoed: true)
                } else {
                    try await deliverHost(f, runner: runner) {
                        if wake == 2 { await runner.testConsumeQuietEvents(streamed, session: f.session, runID: runID, owner: owner) }
                    }
                    if wake != 2 { await runner.testConsumeQuietEvents(streamed, session: f.session, runID: runID, owner: owner) }
                }
            }
            f.session.onSourceItemsChanged = existingSourceCallback
            XCTAssertEqual(eligible, wake != 3)
            if wake == 3 {
                XCTAssertFalse(observedSeal)
                XCTAssertTrue(f.session.items.contains { $0.kind == .assistant && $0.text == "Work completed" && $0.quietCheckInWakeID == nil })
                XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: f.session), "Work completed")
                XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 3, ordinaryThrough: 3))
                continue
            }
            XCTAssertTrue(observedSeal)
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: UInt64(wake), ordinaryThrough: 0))
            XCTAssertEqual(f.session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: f.session, projectionProtection: f.session.transcriptProjectionProtection))
            XCTAssertEqual(f.session.transcript.turns.last?.retentionTier, .full)
            XCTAssertEqual(f.session.transcript.turns.last?.quietLocal?.completedAt, initialCompletedAt)
            previousWakeIDs.insert(f.wakeID)
            XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
            XCTAssertEqual(
                f.session.items.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.kind),
                wake == 2 ? [.system, .toolResult, .assistant] : [.system, .toolResult]
            )
            if wake == 2 {
                XCTAssertNotEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: f.session), "All clear.")
            }
        }
        await controller.shutdown()
    }

    func testAntigravityFiveConsecutiveCyclesAndContaminatedForwardRecovery() async throws {
        let output = ToolOutputFormatter.rawJSONString(AgentSelfNoopTool.acknowledgement)
        let contaminatedReply = "[rp:noop] Wait, I should not have echoed that."
        let f = try AgentSelfNoopTests.Fixture(ordinaryRows: [
            .user("Earlier task"),
            .assistant(contaminatedReply)
        ], agent: .antigravity)
        let session = f.session
        let harness = AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            sessionLinkHost: f.window.agentModeViewModel
        )
        let runner = ACPIntegratedAgentModeRunner(
            hooks: harness.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp, antigravityHostIsDrained: { _ in true }
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
        var quietWakeIDs: Set<UUID> = []
        var staleOwner: AgentRunOwnership?
        for cycle in 1 ... 5 {
            if cycle > 1 {
                f.window.agentModeViewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
                try f.beginNextAttempt()
                session.quietLedger.markRoutineWake(owner: f.owner, wakeID: f.wakeID)
            }
            let runID = try XCTUnwrap(session.runID)
            try release(f, controller: controller)
            let placement = session.reserveHostMarkerPlacement()
            let hostFirst = cycle.isMultiple(of: 2)
            let mailboxFirst = cycle == 2 || cycle == 5
            try await runner.testSettleQuietReplay(session: session, runID: runID, owner: f.owner, controller: controller) {
                if hostFirst {
                    try await deliverHost(f, runner: runner, mailboxBeforeBody: mailboxFirst)
                }
                let callID = "cycle-call-\(cycle)"
                let updates: [[String: Any]] = [
                    ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Checking "]],
                    ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "status"]],
                    ["sessionUpdate": "tool_call", "toolCallId": callID, "name": "mcp_RepoPromptCE_self_noop", "status": "pending", "rawInput": [:] as [String: Any]],
                    ["sessionUpdate": "tool_call_update", "toolCallId": callID, "status": "in_progress"],
                    ["sessionUpdate": "tool_call_update", "toolCallId": callID, "status": "completed", "rawOutput": output]
                ]
                let events = await controller.test_replayQuietNotifications(
                    updates.map { ("session/update", ["sessionId": "live", "update": $0]) },
                    sessionID: "live", loadReplay: false
                )
                XCTAssertFalse(events.isEmpty, "cycle \(cycle)")
                for case let .stream(result) in events {
                    session.noteAcceptedStream(result, owner: f.owner)
                    if let tool = AgentToolStreamEvent.from(result) {
                        XCTAssertTrue(runner.handleToolStreamEvent(tool, session: session))
                    }
                }
                if !hostFirst {
                    try await deliverHost(f, runner: runner, mailboxBeforeBody: mailboxFirst)
                }
                let markerTime = Date().addingTimeInterval(hostFirst ? 1 : -1)
                XCTAssertTrue(session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: markerTime, sequenceIndex: placement.sequenceIndex),
                    placement: placement
                ))
                var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: "end_turn")
                stop.antigravityQuietEvidence = .idleStartEndTurn
                session.noteAcceptedStream(stop, owner: f.owner)
            }
            quietWakeIDs.insert(f.wakeID)
            staleOwner = f.owner
            XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: UInt64(cycle), ordinaryThrough: 0), "cycle \(cycle)")
            f.window.agentModeViewModel.refreshDerivedTranscriptState(for: session, publishActivePresentation: false)
            let local = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertTrue(local.workingRows.contains { $0.text == contaminatedReply }, "Contaminated ordinary history must stay intact without rewrite")
            XCTAssertFalse(local.workingRows.contains { $0.toolName == MCPWindowToolName.selfNoop })
            XCTAssertTrue(Set(local.workingRows.map(\.id)).isDisjoint(with: quietWakeIDs))
        }

        // Delayed duplicate callback for an earlier sealed owner cannot reopen its seal or poison the next turn.
        if let staleOwner {
            session.noteAcceptedStream(.init(type: "content", text: "late stale delta"), owner: staleOwner)
            session.quietLedger.observeACPRequest(owner: staleOwner, kind: .other)
        }
        XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 5, ordinaryThrough: 0))

        // Real warning mentioning the retired token immediately afterward stays visible and ordinary.
        try f.beginNextAttempt()
        session.quietLedger.markRoutineWake(owner: f.owner, wakeID: f.wakeID)
        let warningRunID = try XCTUnwrap(session.runID)
        try release(f, controller: controller)
        let warningText = "Warning: upstream log mentions [rp:noop] failure."
        try await runner.testSettleQuietReplay(session: session, runID: warningRunID, owner: f.owner, controller: controller) {
            session.noteAcceptedStream(.init(type: "content", text: warningText), owner: f.owner)
            session.appendItem(.assistant(warningText, sequenceIndex: session.nextSequenceIndex))
            var stop = AIStreamResult(type: "message_stop", text: nil, stopReason: "end_turn")
            stop.antigravityQuietEvidence = .idleStartEndTurn
            session.noteAcceptedStream(stop, owner: f.owner)
        }
        XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 6, ordinaryThrough: 6))
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), warningText)
        await controller.shutdown()
    }

    func testAcknowledgedLaneMarkerDoesNotSplitBufferedAssistantURL() throws {
        let (h, s, _, _) = fixture(.antigravity)
        let stream = h.host.streamRuntime
        let revision = s.sourceItemsRevision
        let placement = s.reserveHostMarkerPlacement()
        let key = placement.sequenceIndex
        XCTAssertEqual(s.sourceItemsRevision, revision)
        stream.enqueueAssistantDelta("Open http://127.0.0.1", session: s)
        stream.flushPendingAssistantDelta(s)
        let assistantID = try XCTUnwrap(s.items.last?.id)
        stream.enqueueAssistantDelta(":47613/", session: s)
        let marker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: key)
        XCTAssertTrue(s.appendAcceptedHostMarker(marker, placement: placement))
        XCTAssertFalse(s.appendAcceptedHostMarker(marker, placement: placement))
        stream.flushPendingAssistantDelta(s)
        let rows = s.items.filter { $0.sequenceIndex >= key }
        XCTAssertEqual(rows.map(\.kind), [.system, .assistant])
        XCTAssertEqual(rows.last?.id, assistantID)
        XCTAssertEqual(rows.last?.text, "Open http://127.0.0.1:47613/")
    }

    func testAcceptedMarkerFromClearedChatDoesNotFillReusedSequence() {
        let (_, session, _, _) = fixture(.antigravity)
        session.appendItem(.assistant("Before clear"))
        let stalePlacement = session.reserveHostMarkerPlacement()

        session.setItemsSilently([], reason: .clearedChat)
        session.nextSequenceIndex = 0
        let newPrefix = AgentChatItem.assistant("New prefix")
        session.appendItem(newPrefix)
        let currentPlacement = session.reserveHostMarkerPlacement()
        XCTAssertEqual(currentPlacement.sequenceIndex, stalePlacement.sequenceIndex)
        let newResponse = AgentChatItem.assistant("New response")
        session.appendItem(newResponse)

        let appendSequence = session.nextSequenceIndex
        let lateMarker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: stalePlacement.sequenceIndex)
        XCTAssertTrue(session.appendAcceptedHostMarker(lateMarker, placement: stalePlacement))
        XCTAssertEqual(session.items.map(\.id), [newPrefix.id, newResponse.id, lateMarker.id])
        XCTAssertEqual(session.items.last?.sequenceIndex, appendSequence)

        let currentMarker = AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: currentPlacement.sequenceIndex)
        XCTAssertTrue(session.appendAcceptedHostMarker(currentMarker, placement: currentPlacement))
        XCTAssertEqual(session.items.map(\.id), [newPrefix.id, currentMarker.id, newResponse.id, lateMarker.id])
    }

    func testReservedMarkerAndExactDeclarationRetentionPreserveQuietProof() async throws {
        let variants = ["exact", "retired-prefix-marker", "changed-invocation", "changed-outcome", "changed-text", "removed-row", "unchanged", "other-reason"]
        for variant in variants {
            let oldMarker = variant == "retired-prefix-marker"
                ? AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: 1)
                : nil
            let f = try AgentSelfNoopTests.Fixture(ordinaryRows: oldMarker.map {
                [.user("Existing ordinary request"), $0, .assistant("Existing ordinary conclusion")]
            })
            let placement = f.session.reserveHostMarkerPlacement()
            let key = placement.sequenceIndex
            _ = try await f.body()
            f.appendDeclaration()
            f.session.noteAcceptedStream(.init(type: "content", text: "."), owner: f.owner)
            f.session.appendItem(.assistant("."))
            XCTAssertTrue(f.session.appendAcceptedHostMarker(
                .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: key), placement: placement
            ))
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), key)
            var replacement = f.session.items
            let index = try XCTUnwrap(replacement.firstIndex { $0.kind == .toolResult && $0.toolName == "self_noop" })
            let original = replacement[index]
            let sanitized = try XCTUnwrap(AgentToolResultPersistencePolicy.sanitizedToolResult(for: original))
            XCTAssertTrue(sanitized.shouldRetainEphemeralRawPayload)
            XCTAssertNotEqual(sanitized.resultJSON, original.toolResultJSON)
            if variant != "unchanged" {
                replacement[index].text = sanitized.text
                replacement[index].toolResultJSON = sanitized.resultJSON
            }
            switch variant {
            case "changed-invocation": replacement[index].toolInvocationID = UUID()
            case "changed-outcome": replacement[index].toolIsError = true
            case "changed-text": replacement[index].text += " changed"
            case "removed-row": replacement.removeLast()
            default: break
            }
            if let oldMarker {
                XCTAssertTrue(f.session.liveItemIDs.contains(oldMarker.id))
                XCTAssertTrue(f.session.quietLedger.registerHostMarker(oldMarker))
                let anchor = try XCTUnwrap(f.session.fullTranscriptProjection.rowAnchorIndex.removeValue(forKey: oldMarker.id))
                f.session.reconcileQuietSourceIDs(previousAnchors: [oldMarker.id: anchor])
                XCTAssertTrue(f.session.quietLedger.hostMarkerIDs.contains(oldMarker.id))
                replacement.removeAll { $0.id == oldMarker.id }
            }
            if variant == "other-reason" {
                f.session.setItemsSilently(replacement, reason: .pendingToolFinalizationRepair)
            } else {
                f.session.setItemsSilentlyForRetentionCompaction(replacement)
            }
            if let oldMarker {
                XCTAssertFalse(f.session.liveItemIDs.contains(oldMarker.id))
                XCTAssertFalse(f.session.quietLedger.hostMarkerIDs.contains(oldMarker.id))
            }
            let quiet = variant == "exact" || variant == "retired-prefix-marker"
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), quiet ? key : nil, variant)
            XCTAssertEqual(f.seal()?.ordinaryThrough, quiet ? 0 : 1, variant)
            let rows = f.session.items.filter { $0.sequenceIndex >= key }
            XCTAssertEqual(rows.first?.id, f.wakeID, variant)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, variant)
        }
    }

    func testOlderRowRekeyedAcrossAttemptBoundaryInvalidatesWithoutRangeScan() async {
        let (h, s, owner, _) = fixture()
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, owner)
        let next = s.beginRunAttempt(source: "rekey-boundary")
        s.quietLedger.markRoutineWake(owner: next, wakeID: UUID())
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: next))
        s.mutateItem(at: 0) { $0.sequenceIndex = s.nextSequenceIndex }
        XCTAssertNil(s.quietLedger.candidateStartKey(owner: next))
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, next)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testClearAndFreshAttemptRangesDoNotRequireAllocatorRepairOrCounterReset() async {
        let (h, s, owner, _) = fixture()
        s.appendItem(.assistant("[ack]"))
        s.setItemsSilently([], reason: .clearedChat)
        s.nextSequenceIndex = 0 // The existing clear writer, under the same source binding.
        _ = await commit(h, s, owner)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        let next = s.beginRunAttempt(source: "after-clear")
        s.quietLedger.markRoutineWake(owner: next, wakeID: UUID())
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: next), "A fresh post-clear allocator range is valid, but still needs a declaration")
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, next)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testRawClaudeUndeclaredFinishedMessagesAndSilenceRemainOrdinaryAtBarrier() async {
        let cases: [[String]] = [
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success","result":"[ack]"}"#],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[ack]"}"#
            ],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[ack]"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[ack]"}"#
            ],
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success"}"#],
            // A result without its completion subtype is not positively successful metadata.
            [#"{"type":"result","result":"[ack]"}"#]
        ]
        for wire in cases {
            let (h, s, owner, runID) = fixture()
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            let events = wire.flatMap { translator.parseNDJSONLine(Data($0.utf8)) }.map { NativeAgentRuntimeEvent.stream($0) }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, "\(wire)")
        }
    }

    func testClaudeControllerCodecKeepsUndeclaredSilenceAndUnknownActivityOrdinary() async {
        for wire in [
            #"{"type":"system","subtype":"init"}"#,
            #"{"type":"system","subtype":"task_started","task_id":"background"}"#,
            #"{"type":"system","subtype":"task_notification"}"#,
            #"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use"}}}"#,
            #"{"type":"stream_event","event":{"type":"future_event"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"prose"}]}}"#,
            #"{"type":"future_activity"}"#,
            #"{"type":"control_request","request_id":"unknown","request":{"subtype":"future_request"}}"#,
            #"{"type":"control_request","request_id":"permission","request":{"subtype":"can_use_tool","tool_name":"mcp__RepoPrompt__get_file_tree","input":{}}}"#,
            #"{"type":"result","result":"[ack]"}"#,
            "malformed provider line"
        ] {
            let (h, s, owner, runID) = fixture()
            let controller = ClaudeNativeProcessSessionController(
                host: ClaudeNativeSessionAppHost(),
                runID: runID, tabID: s.tabID, windowID: -1, workspacePath: nil,
                config: .agentMode(commandName: "/usr/bin/false")
            )
            await controller.test_installConfigurationTransport(write: { _ in })
            let stream = await controller.events
            let turnID = await controller.test_beginTurnTracking()
            s.claudeExpectedTurnIDs.insert(turnID)
            await controller.test_receiveConfigurationResponseLine(Data(wire.utf8))
            if !wire.contains(#""type":"result""#) {
                await controller.test_receiveConfigurationResponseLine(Data(#"{"type":"result","subtype":"success","result":"[ack]"}"#.utf8))
            }
            await controller.shutdown()
            var events: [NativeAgentRuntimeEvent] = []
            for await event in stream {
                events.append(event)
            }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
            let completed = await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
            XCTAssertTrue(completed, "The real runner accepted its expected normal completion")
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, wire)
        }
    }

    func testClaudeControllerStreamingFinalizationPreservesOrdinaryAuthoritativeReplacement() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"one","type":"message","role":"assistant","content":[]}}}"#
        let blockStart = #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#
        let blockStop = #"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#
        let stop = #"{"type":"stream_event","event":{"type":"message_stop"}}"#
        for text in ["[ack]", "prose"] {
            let delta = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}}"#
            await assertClaudeControllerUndeclaredCompletion([start, blockStart, delta, blockStop, stop], expectedTexts: ["[ack]"])
        }
        // Final authoritative replacement follows the same ordinary bubble policy;
        // there is no separate quiet-only message-boundary grammar.
        let prose = #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#
        let ack = #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[ack]"}]}}"#
        await assertClaudeControllerUndeclaredCompletion([prose, stop, ack, stop], expectedTexts: ["prose", "[ack]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[ack]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
    }

    func testClaudeControllerMalformedMessageStartCannotBorrowFinishedMessageQuietProof() async {
        for message in [#"{}"#, #"{"id":7}"#, #"{"id":""}"#] {
            await assertClaudeControllerUndeclaredCompletion([
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"stream_event","event":{"type":"message_stop"}}"#,
                #"{"type":"stream_event","event":{"type":"message_start","message":\#(message)}}"#
            ], expectedTexts: ["[ack]"], expectsUncertainty: true)
        }
    }

    func testClaudeControllerMalformedAssistantTextValuesRemainOrdinaryBeforeAuthoritativeAck() async {
        for type in ["assistant", "message"] {
            for field in ["", #", "text":null"#, #", "text":42"#] {
                // Interpolate raw JSON fields without coercing invalid values into Strings.
                let block = #"{"type":"text"\#(field)}"#
                await assertClaudeControllerUndeclaredCompletion([
                    #"{"type":"\#(type)","message":{"id":"m","content":[\#(block)]}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
            }
        }
    }

    func testClaudeControllerMalformedSuccessfulResultValuesRemainOrdinary() async {
        for value in [#"{"unexpected":"content"}"#, #"["content"]"#, "42", "null", "true"] {
            await assertClaudeControllerUndeclaredCompletion(
                [], expectedTexts: [], finalResultValue: value, expectsUncertainty: true
            )
        }
        // Omitted and well-formed empty output are ordinary undeclared completions, not uncertainty.
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: "")
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[ack]"])
    }

    func testClaudeControllerMalformedKnownDeltaPayloadsRemainOrdinary() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in [nil, "null", "42"] as [String?] {
                let data = value.map { #", "\#(field)":\#($0)"# } ?? ""
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)"\#(data)}}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
            }
        }
    }

    func testClaudeControllerMalformedKnownBlockPayloadsRemainOrdinary() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text", "text"), ("thinking", "thinking")] {
            for value in [nil, "null", "42"] as [String?] {
                let data = value.map { #", "\#(field)":\#($0)"# } ?? ""
                let block = #"{"type":"\#(type)"\#(data)}"#
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":\#(block)}}"#
                ], expectedTexts: ["[ack]"], expectsUncertainty: true)
                if type == "thinking" {
                    await assertClaudeControllerUndeclaredCompletion([
                        #"{"type":"assistant","message":{"id":"m","content":[\#(block)]}}"#
                    ], expectedTexts: ["[ack]"], expectsUncertainty: true)
                }
            }
        }
    }

    func testClaudeControllerWellFormedEmptyReasoningAndSameItemReplacementStayUndeclaredOrdinaryWithoutUncertainty() async {
        for content in [
            #"[{"type":"text","text":""}]"#,
            "[]",
            "\"\"",
            #""prose""#,
            #"[{"type":"thinking","thinking":"reasoning"}]"#,
            #"[{"type":"thinking","thinking":""}]"#
        ] {
            await assertClaudeControllerUndeclaredCompletion([
                #"{"type":"assistant","message":{"id":"m","content":\#(content)}}"#
            ], expectedTexts: ["[ack]"])
        }
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in ["", "ordinary streamed prefix"] {
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)","\#(field)":"\#(value)"}}}"#
                ], expectedTexts: ["[ack]"])
            }
        }
        for (type, field) in [("text", "text"), ("thinking", "thinking")] {
            await assertClaudeControllerUndeclaredCompletion([
                start, #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"\#(type)","\#(field)":""}}}"#
            ], expectedTexts: ["[ack]"])
        }
    }

    func testClaudeConsumerBindingReplacementRejectsStaleSemanticAndTerminalWhileSameIDRemainsOrdinary() async throws {
        try await assertConsumerBindingReplacementSafety(claude: true)
    }

    func testACPConsumerBindingReplacementRejectsStaleSemanticAndTerminalWhileSameIDRemainsOrdinary() async throws {
        try await assertConsumerBindingReplacementSafety(claude: false)
    }

    private func assertConsumerBindingReplacementSafety(claude: Bool) async throws {
        for replacesBinding in [false, true] {
            let h = AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
            // ACP's consumer is provider-neutral; use the same supported quiet-ledger fixture as
            // the existing ACP approval test. This does not enable shipped Devin quiet behavior.
            let s = h.makeSession(agent: claude ? .claudeCode : .codexExec)
            h.host.test_installLiveSession(s)
            let sessionID = UUID()
            let installed = try XCTUnwrap(h.host.test_installPersistentSessionBinding(sessionID: sessionID, on: s))
            let runID = UUID()
            s.installRunID(runID)
            s.runState = .running
            let owner = s.beginRunAttempt(source: "binding-consumer-control")
            s.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            let gate = QuietIngressGate()
            let base = try XCTUnwrap(h.hooks)
            var semanticIngressCount = 0
            let hooks = AgentModeRunService.Hooks(
                usage: base.usage, attachments: base.attachments, presentation: base.presentation,
                bindingObservation: base.bindingObservation, queuedWorkRecovery: base.queuedWorkRecovery,
                persistence: base.persistence,
                transcript: .init(
                    handleHeadlessStreamResult: { result, session, runID, attemptID in
                        if result.type == "usage" { await gate.pass() }
                        if result.type == "event" { semanticIngressCount += 1 }
                        await base.transcript.handleHeadlessStreamResult(result, session, runID, attemptID)
                    },
                    finalizeStreamingItems: base.transcript.finalizeStreamingItems,
                    finalizePendingToolCalls: base.transcript.finalizePendingToolCalls,
                    finalizePendingToolCallsWithUpperBound: base.transcript.finalizePendingToolCallsWithUpperBound,
                    flushPendingAssistantDelta: base.transcript.flushPendingAssistantDelta,
                    beginClaudeProviderOutputSegment: base.transcript.beginClaudeProviderOutputSegment,
                    clearPendingAssistantDelta: base.transcript.clearPendingAssistantDelta
                ),
                providerInput: base.providerInput, interactions: base.interactions,
                terminalSettlement: base.terminalSettlement, continuation: base.continuation
            )
            let turnID = UUID()
            s.claudeExpectedTurnIDs.insert(turnID)
            let results = [AIStreamResult(type: "usage", text: nil), .init(type: "event", text: "semantic activity"), .init(type: "final_content", text: "[ack]", contentMessageID: "m")]
            let task = Task { @MainActor in
                if claude {
                    let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
                    return await runner.testConsumeQuietEvents(results.map(NativeAgentRuntimeEvent.stream) + [.turnCompleted(turnID: turnID, status: .completed)], session: s, runID: runID, owner: owner)
                }
                let runner = ACPIntegratedAgentModeRunner(
                    hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(), toolTrackingHooks: .noOp
                )
                await runner.testConsumeQuietEvents(results.map(NormalizedAgentRuntimeEvent.stream) + [.terminal(state: .completed, errorText: nil)], session: s, runID: runID, owner: owner)
                return false // ACP's existing test seam intentionally discards its outcome.
            }
            defer { gate.open()
                task.cancel()
            }
            await gate.waitUntilEntered()
            XCTAssertTrue(s.isCurrentRunAttemptForCurrentBinding(owner))
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner), "Paused before semantic ingress")
            let replacement = try XCTUnwrap(h.host.test_installPersistentSessionBinding(sessionID: replacesBinding ? UUID() : sessionID, on: s))
            XCTAssertEqual(replacement == installed, !replacesBinding)
            XCTAssertEqual(s.isCurrentRunAttemptForCurrentBinding(owner), !replacesBinding)
            let replacementFacts = s.quietLedger.facts
            let replacementSequence = s.runLifecycle.liveness?.lastAcceptedSequence
            if replacesBinding { XCTAssertNil(s.quietRunFacts(capturedState: .running), "Retired owner is unknown, not freshly ordinary") }
            gate.open()
            let consumedNormalTerminal = await task.value
            if claude { XCTAssertEqual(consumedNormalTerminal, !replacesBinding) }
            XCTAssertEqual(semanticIngressCount, replacesBinding ? 0 : 1, "The real consumer rejects stale events before the semantic VM hook")
            XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), replacesBinding ? [] : ["[ack]"])
            if replacesBinding {
                XCTAssertEqual(s.runLifecycle.liveness?.lastAcceptedSequence, replacementSequence)
                let revision = await commit(h, s, owner)
                XCTAssertNil(revision, "Normal old terminal cannot seal under the replacement binding")
                XCTAssertEqual(s.quietLedger.facts, replacementFacts)
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
                XCTAssertNil(s.quietRunFacts(capturedState: .running))
                XCTAssertTrue(s.endRunAttempt(ifCurrent: owner, source: "retired-binding-consumer-control"))
                XCTAssertEqual(s.quietLedger.facts, replacementFacts, "Old central end cannot advance replacement facts")
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
            } else {
                XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Accepted semantic activity made the still-current owner ordinary")
                let revision = await commit(h, s, owner)
                XCTAssertNotNil(revision)
                XCTAssertEqual(s.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: 1))
                XCTAssertTrue(s.quietLedger.hiddenSourceIDs.isEmpty)
            }
        }
    }

    @MainActor
    private final class QuietIngressGate {
        private var entered = false
        private var opened = false
        private var entryWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        func pass() async {
            entered = true
            entryWaiter?.resume()
            entryWaiter = nil
            if !opened { await withCheckedContinuation { releaseWaiter = $0 } }
        }

        func waitUntilEntered() async {
            if !entered { await withCheckedContinuation { entryWaiter = $0 } }
        }

        func open() {
            opened = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private func assertClaudeControllerUndeclaredCompletion(
        _ wire: [String],
        expectedTexts: [String],
        finalText: String? = "[ack]",
        finalResultValue: String? = nil,
        expectsUncertainty: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let (h, s, owner, runID) = fixture()
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner), file: file, line: line)
        let controller = ClaudeNativeProcessSessionController(
            host: ClaudeNativeSessionAppHost(),
            runID: runID, tabID: s.tabID, windowID: -1, workspacePath: nil,
            config: .agentMode(commandName: "/usr/bin/false")
        )
        await controller.test_installConfigurationTransport(write: { _ in })
        let stream = await controller.events
        let turnID = await controller.test_beginTurnTracking()
        s.claudeExpectedTurnIDs.insert(turnID)
        let result = finalResultValue.map { #"{"type":"result","subtype":"success","result":\#($0)}"# }
            ?? finalText.map { #"{"type":"result","subtype":"success","result":"\#($0)"}"# }
            ?? #"{"type":"result","subtype":"success"}"#
        for payload in [#"{"type":"system","subtype":"session_state_changed","session_state":"running"}"#]
            + wire + [result, #"{"type":"system","subtype":"session_state_changed","session_state":"idle"}"#]
        {
            await controller.test_receiveConfigurationResponseLine(Data(payload.utf8))
        }
        // A genuine result + idle completion must arrive before shutdown can recover anything.
        var iterator = stream.makeAsyncIterator()
        var events: [NativeAgentRuntimeEvent] = []
        while let event = await iterator.next() {
            events.append(event)
            if case .turnCompleted = event { break }
        }
        await controller.shutdown()
        while let event = await iterator.next() {
            events.append(event)
        }
        let completedTurnIDs = events.compactMap { event -> UUID? in
            if case let .turnCompleted(id, status) = event {
                XCTAssertEqual(status, .completed, file: file, line: line)
                return id
            }
            return nil
        }
        XCTAssertEqual(completedTurnIDs, [turnID], file: file, line: line)
        let streams = events.compactMap { event -> AIStreamResult? in
            if case let .stream(result) = event { return result }
            return nil
        }
        XCTAssertEqual(streams.filter { $0.type == "session_state_changed" }.compactMap(\.text), ["running", "idle"], file: file, line: line)
        XCTAssertFalse(streams.contains { $0.text == "Provider completion recovery" }, file: file, line: line)
        let uncertaintyIndex = streams.firstIndex { $0.type == "event" }
        XCTAssertEqual(streams.count { $0.type == "event" }, expectsUncertainty ? 1 : 0, "\(wire)", file: file, line: line)
        if let uncertaintyIndex, let finalIndex = streams.firstIndex(where: { $0.type == "final_content" }) {
            XCTAssertLessThan(uncertaintyIndex, finalIndex, file: file, line: line)
        }
        let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
        let completed = await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
        XCTAssertTrue(completed, file: file, line: line)
        XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), expectedTexts, file: file, line: line)
        var notified = 0
        h.onTurnComplete = { notified += 1 }
        let revision = await commit(h, s, owner)
        XCTAssertNotNil(revision, file: file, line: line)
        XCTAssertEqual(notified, 1, file: file, line: line)
        XCTAssertNil(s.activeRunOwnership, file: file, line: line)
        h.host.refreshDerivedTranscriptState(for: s, publishActivePresentation: false)
        let projection = s.workingTranscriptProjection
        let presentation = AgentTranscriptPresentationSnapshot(
            revision: 1, visibleBlocks: projection.workingBlocks, workingBlocks: projection.workingBlocks,
            visibleRows: projection.workingRows, workingRows: projection.workingRows,
            rowAnchorIndex: projection.rowAnchorIndex, anchorBlockIndex: projection.anchorBlockIndex
        )
        let display = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation, archivedBlocks: s.archivedTranscriptSnapshot.blocks, hiddenSourceIDs: s.quietLedger.hiddenSourceIDs)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1), "\(wire)", file: file, line: line)
        XCTAssertEqual(display.presentation.visibleRows.map(\.text), expectedTexts, "\(wire)", file: file, line: line)
        XCTAssertEqual(s.quietLedger.hiddenSourceIDs.isEmpty, true, file: file, line: line)
    }

    func testSemanticIngressBeforeSuppressionAndStaleCallbackCannotPoisonCurrentOwner() async {
        for type in ["tool_call", "tool_result", "tool_progress", "auth_status", "task_progress", "error", "system", "unclassified"] {
            let (h, s, owner, runID) = fixture()
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: UUID())
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: owner.attemptID)
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), type)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        }
    }

    func testNaturalIngressDoesNotTraverseRangeUntilPositivelyRoutineTerminalCandidate() {
        var ledger = AgentRunQuietLedger()
        let owner = AgentRunOwnership(binding: AgentRunBindingIdentity(tabID: UUID(), persistentSessionID: nil))
        ledger.begin(owner: owner, startKey: 0, provider: .codexExec)
        var visits = 0
        let rows = (0 ..< 10000).lazy.map { index in
            visits += 1
            return AgentChatItem.thinking("thinking", sequenceIndex: index)
        }
        _ = ledger.settle(
            owner: owner,
            terminalState: .completed,
            classifiesQuietCheckIn: true,
            endKey: 9999,
            rangeIsComplete: true,
            rows: rows
        )
        XCTAssertEqual(visits, 0, "Unmarked natural attempt never traverses even a supplied lazy range")
    }
}

extension AgentQuietCheckInLifecycleTests {
    func testACPApprovalCancellationAndBothWaitingStatesKeepAcceptedInteraction() async {
        let (h, s, owner, runID) = fixture(.codexExec)
        let runner = ACPIntegratedAgentModeRunner(
            hooks: h.hooks,
            terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp
        )
        let approval = AgentApprovalRequest(
            requestID: .acp("approval"),
            method: "session/request_permission",
            kind: .commandExecution,
            threadID: "current",
            turnID: "current",
            itemID: "tool"
        )
        await runner.testConsumeQuietEvents([.approvalRequested(approval), .approvalCancelled(approval.requestID)], session: s, runID: runID, owner: owner)
        XCTAssertNil(s.pendingApproval)
        XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Typed interaction survives cancellation without a tool row")
        XCTAssertTrue(s.items.isEmpty)
        _ = await commit(h, s, owner)
        XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        for state in [AgentSessionRunState.waitingForApproval, .waitingForQuestion] {
            let (_, waiting, waitingOwner, _) = fixture()
            waiting.runState = state
            waiting.runState = .running
            XCTAssertNil(waiting.quietLedger.candidateStartKey(owner: waitingOwner))
        }
    }

    func testACPConcurrentApprovalEventsPreserveFIFOAndExactCancellation() async {
        let (h, s, owner, runID) = fixture(.codexExec)
        _ = h
        let runner = ACPIntegratedAgentModeRunner(
            hooks: h.hooks,
            terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp
        )
        func approval(_ providerID: String) -> AgentApprovalRequest {
            AgentApprovalRequest(
                requestID: .acp(providerID),
                method: "session/request_permission",
                kind: .commandExecution,
                threadID: "current",
                turnID: "current",
                itemID: providerID
            )
        }
        let first = approval("first")
        let second = approval("second")
        let third = approval("third")

        await runner.testConsumeQuietEvents([
            .approvalRequested(first),
            .approvalRequested(second),
            .approvalRequested(third)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [first, second, third])
        XCTAssertEqual(s.pendingApproval, first, "The visible singular card remains the FIFO head")
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(second.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [first, third], "Cancellation removes the exact non-head request")
        XCTAssertEqual(s.pendingApproval, first)
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(first.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertEqual(s.pendingApprovals, [third], "Removing the head promotes the next queued approval")
        XCTAssertEqual(s.pendingApproval, third)
        XCTAssertEqual(s.runState, .waitingForApproval)

        await runner.testConsumeQuietEvents([
            .approvalCancelled(third.requestID)
        ], session: s, runID: runID, owner: owner)
        XCTAssertTrue(s.pendingApprovals.isEmpty)
        XCTAssertNil(s.pendingApproval)
        XCTAssertEqual(s.runState, .running)
    }

    func testDevinRawUnknownPlanEchoAndControllerForeignLoadFencesRemainDisabledTogether() async throws {
        for providerID in [ACPProviderID.devin, .openCode] {
            for (method, update) in [
                ("session/update", [String: Any]()), ("session/update", ["sessionUpdate": 7]),
                ("session/update", ["sessionUpdate": "future_activity"]), ("session/update", ["sessionUpdate": "plan"]),
                ("session/update", ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "own or foreign fragment"]]),
                ("future/method", [:])
            ] {
                for variant in 0 ..< 4 {
                    let provider = AgentSessionLinkCapturingACPProvider(providerID: providerID, commandPath: "/usr/bin/false")
                    provider.usesDefaultNormalizer = true
                    let request = ACPRunRequest(
                        agentKind: providerID == .devin ? .devin : .openCode,
                        modelString: nil,
                        workspacePath: nil,
                        resumeSessionID: nil,
                        attachments: [],
                        taskLabelKind: nil
                    )
                    let controller = try ACPAgentSessionController(provider: provider, runRequest: request)
                    let params: [String: Any] = variant == 3 ? ["sessionId": "current", "update": "malformed"]
                        : ["sessionId": variant == 1 ? "foreign" : "current", "update": update]
                    let events = await controller.test_replayQuietNotifications([(method, params)], sessionID: "current", loadReplay: variant == 2)
                    let expectedCount = providerID == .devin && variant != 1 && variant != 2 ? 1 : 0
                    XCTAssertEqual(events.count, expectedCount, "\(providerID) \(method) \(variant)")
                    let (h, s, owner, runID) = fixture(providerID == .devin ? .devin : .openCode)
                    let runner = ACPIntegratedAgentModeRunner(
                        hooks: h.hooks,
                        terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
                        toolTrackingHooks: .noOp
                    )
                    let sequenceBefore = s.runLifecycle.liveness?.lastAcceptedSequence ?? 0
                    await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
                    XCTAssertEqual(s.runLifecycle.liveness?.lastAcceptedSequence, sequenceBefore + 1 + UInt64(expectedCount))
                    XCTAssertTrue(s.items.isEmpty, "Uncertainty uses existing non-rendering stream, never a UI row")
                    _ = await commit(h, s, owner)
                    XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
                }
            }
        }
        XCTAssertFalse(AgentSessionLinkPrompts.supportsQuietCheckIn(.devin), "One shared predicate keeps future copy and classification disabled together")
    }
}

extension AgentQuietCheckInLifecycleTests {
    func testClaudeTranslatorAndNativeIngressPreserveUnknownOutputBeforeSuppression() async throws {
        let cases: [(String, String)] = [
            ("unknown-assistant-output", #"{"type":"assistant","message":{"id":"w0e-message","content":[{"type":"future_output","value":"opaque"}]}}"#),
            ("unknown-stream-output", #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"future_delta","value":"opaque"}}}"#),
            ("malformed-text-output", #"{"type":"assistant","message":{"id":"w0e-message","content":[{"type":"text","text":17}]}}"#),
            ("system-metadata", #"{"type":"system","subtype":"future_metadata","metadata":{"value":17}}"#)
        ]
        for (label, wire) in cases {
            let (h, s, owner, runID) = fixture()
            defer { s.saveDebounceTask?.cancel() }
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            let normalized = translator.parseNDJSONLine(Data(wire.utf8))
            XCTAssertEqual(normalized.map(\.type), ["event"], label)
            XCTAssertNil(normalized.first?.text, "No new model-facing text: \(label)")
            guard let decoded = try ClaudeCompatiblePluginProtocolCodec.decodeLine(Data(wire.utf8)),
                  case let .streamPayload(payload) = decoded
            else {
                XCTFail("Expected the actual codec's stream payload: \(label)")
                continue
            }
            var providerTranslator = ClaudeCompatiblePluginNDJSONTranslator()
            let dtoResults = providerTranslator.parseStreamPayload(payload).map { ClaudeCompatibleProviderRuntimeBridge.streamResult(from: $0) }
            XCTAssertEqual(dtoResults.map(\.type), normalized.map(\.type), "Both entry points preserve the same negative evidence: \(label)")
            for result in normalized {
                await h.host.test_handleStreamResult(result, session: s, runID: runID, runAttemptID: owner.attemptID)
            }
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "The semantic owner sees negative evidence without the native raw guard: \(label)")
            // Real native codec/controller emits negative evidence before the runner's VM hook.
            await assertClaudeControllerUndeclaredCompletion([wire], expectedTexts: [], finalText: nil, expectsUncertainty: true)
        }
    }
}
