import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptClaudeProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import XCTest
@_spi(TestSupport) @testable import RepoPromptApp

@AgentSessionActor
final class AgentQuietCheckInLifecycleTests: XCTestCase {
    private func fixture(_ agent: AgentProviderKind = .claudeCode) async -> (AgentSessionLinkRunnerHarness, AgentTabSession, AgentRunOwnership, UUID) {
        let harness = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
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
        prepare: @escaping @AgentSessionActor () -> Void = {}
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
        let (h, s, owner, _) = await fixture()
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
        let (h, s, owner, _) = await fixture()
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
            let (h, s, owner, _) = await fixture()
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
            let (h, s, owner, _) = await fixture()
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

    func testCentralEndMissingBeginAbandonAndBindingRetirementUseExistingAuthority() async {
        let (_, s, first, _) = await fixture()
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
            let (h, s, owner, _) = await fixture()
            let attribution = managed ? AgentCrossSessionAttribution(sourceSessionID: UUID(), sourceName: "Observer", linkID: UUID()) : nil
            s.appendItem(.user("task", crossSessionAttribution: attribution))
            _ = s.removeItem(at: 0)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
            let sealed = s.quietLedger.facts
            s.noteAcceptedTaskInput()
            XCTAssertEqual(s.quietLedger.facts, sealed)
        }
        let (h, s, owner, _) = await fixture()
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
            let (h, s, owner, _) = await fixture()
            var row = AgentChatItem.assistant("[ack]")
            row.isStreaming = true
            s.appendItem(row)
            switch variant {
            case 0: h.host.test_stream.finalizeStreamingItems(in: s)
            case 1: s.setItemsSilentlyForRetentionCompaction(s.items)
            case 2: s.replaceItem(at: 0, with: .assistant("[ack]", sequenceIndex: 0))
            case 3: s.setItemsSilently(s.items, reason: .persistedSessionHydration)
            default: _ = s.removeItem(at: 0)
            }
            if variant <= 1 {
                XCTAssertEqual(s.items.first?.id, row.id)
                XCTAssertEqual(s.items.first?.isStreaming, variant == 1)
                XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner), "The attempt's rows did not change")
            } else {
                XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), "Opaque range mutation cannot qualify")
            }
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1, "[ack] is not the closing token")
        }
    }

    private func antigravityReplayProvider() -> AgentSessionLinkCapturingACPProvider {
        let provider = AgentSessionLinkCapturingACPProvider(providerID: .antigravity, commandPath: "/usr/bin/false")
        provider.usesDefaultNormalizer = true
        return provider
    }

    func testAntigravityEveryRawToolUpdateVetoes() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let start: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "read_file", "status": "in_progress"]
        func changed(_ fields: [String: Any]) -> [String: Any] {
            start.merging(fields) { _, new in new }
        }
        let inputs: [(String, [String: Any])] = [
            ("session", start),
            ("session", changed(["sessionUpdate": "tool_call_update", "status": "completed", "rawOutput": "{}"])),
            ("session", changed(["sessionUpdate": "tool_call_update", "status": "failed"])),
            ("session", changed(["toolCallId": ""])),
            ("session", ["sessionUpdate": "tool_call"]),
            ("session", ["sessionUpdate": "tool_call_update"]),
            ("session", changed(["sessionUpdate": "invalid"])),
            ("session", changed(["sessionUpdate": "config_option_update"])),
            ("session", ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "[rp:noop]"], "rawInput": [:] as [String: Any]]),
            ("foreign", start)
        ]
        for (sessionID, update) in inputs {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": sessionID, "update": update])], sessionID: "session", loadReplay: false
            )
            let results = events.compactMap { event -> AIStreamResult? in
                guard case let .stream(result) = event else { return nil }
                return result
            }
            XCTAssertEqual(results.count { $0.antigravityQuietEvidence == .rejectedTool }, 1, "\(update)")
            let (_, session, owner, _) = await fixture(.antigravity)
            for result in results {
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertEqual(session.quietLedger.firstVeto(owner: owner), .tool, "\(update)")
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
            let (_, session, owner, _) = await fixture(.antigravity)
            for event in events {
                guard case let .stream(result) = event else { continue }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), !neutral)
        }
    }

    func testAntigravityBufferedTitleBeforePromptRequiresCompleteAttribution() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
        for variant in ["title", "future-field", "malformed", "foreign", "missing", "tool"] {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            var update: [String: Any] = ["sessionUpdate": "session_info_update", "title": "Routine check-in"]
            if variant == "future-field" { update["future"] = 42 }
            if variant == "malformed" { update["updatedAt"] = 42 }
            if variant == "tool" { update["toolCallId"] = "unexpected" }
            var params: [String: Any] = ["update": update]
            if variant != "missing" { params["sessionId"] = variant == "foreign" ? "other" : "restored" }
            let events = await controller.test_replayQuietNotifications(
                [("session/update", params)], sessionID: "restored", loadReplay: false, activePrompt: false
            )
            let (_, session, owner, _) = await fixture(.antigravity)
            var sawTitle = false
            for event in events {
                guard case let .stream(result) = event else { continue }
                if result.type == "status" { sawTitle = true }
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertTrue(sawTitle, variant)
            XCTAssertEqual(session.quietLedger.hasOrdinaryOccurrence(owner: owner), !["title", "future-field"].contains(variant), variant)
        }
    }

    /// A CLI upgrade that adds telemetry must not surface every quiet check-in, but a tool, an
    /// unknown kind or another session's update must.
    func testAntigravityTelemetryIsNeutralByKindAndNeverHidesWork() async throws {
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let meta: [String: Any] = ["antigravity": ["future": 1]]
        let text: [String: Any] = ["type": "text", "text": "[rp:noop]", "_meta": meta]
        let telemetry: [[String: Any]] = [
            ["sessionUpdate": "usage_update", "used": 22268, "size": 1_048_576, "cost": ["amount": 0.25, "currency": "USD"]],
            ["sessionUpdate": "session_info_update", "title": "Routine check-in"],
            ["sessionUpdate": "available_commands_update", "availableCommands": [["name": "search", "description": "Search"]]],
            ["sessionUpdate": "config_option_update", "configOptions": [] as [[String: Any]]]
        ]
        let messages: [[String: Any]] = [
            ["sessionUpdate": "agent_message_chunk", "content": text, "messageId": "step-1"],
            ["sessionUpdate": "agent_thought_chunk", "content": text]
        ]
        var cases = messages.map { ("current", $0.merging(["_meta": meta]) { _, new in new }, AgentRunQuietLedger.Veto?.none) }
        for update in telemetry {
            cases.append(("current", update, nil))
            cases.append(("current", update.merging(["_meta": meta, "futureField": ["nested": true]]) { _, new in new }, nil))
            cases.append(("foreign", update, .rejectedUpdate))
        }
        for update in telemetry + messages {
            cases.append(("current", update.merging(["toolCallId": "call"]) { _, new in new }, .tool))
        }
        cases.append(("current", ["sessionUpdate": "future_update", "_meta": meta], .rejectedUpdate))
        cases.append(("current", ["sessionUpdate": "current_mode_update", "currentModeId": "default"], .rejectedUpdate))
        cases.append(("current", messages[0].merging(["futureField": 1]) { _, new in new }, .rejectedUpdate))
        for (sessionID, update, veto) in cases {
            let controller = try ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request)
            let events = await controller.test_replayQuietNotifications(
                [("session/update", ["sessionId": sessionID, "update": update])], sessionID: "current", loadReplay: false
            )
            let (_, session, owner, _) = await fixture(.antigravity)
            for case let .stream(result) in events {
                session.noteAcceptedStream(result, owner: owner)
            }
            XCTAssertEqual(session.quietLedger.firstVeto(owner: owner), veto, "\(sessionID) \(update)")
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

    /// Sends wire updates through the real controller and consumer into this fixture's session.
    private func stream(
        _ updates: [[String: Any]], to f: AgentQuietReplyFixture,
        runner: ACPIntegratedAgentModeRunner, controller: ACPAgentSessionController
    ) async throws {
        let events = await controller.test_replayQuietNotifications(
            updates.map { ("session/update", ["sessionId": "live", "update": $0]) }, sessionID: "live", loadReplay: false
        )
        try await runner.testConsumeQuietEvents(events, session: f.session, runID: XCTUnwrap(f.session.runID), owner: f.owner)
    }

    private func message(_ text: String) -> [String: Any] {
        ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]]
    }

    private func antigravityRunner(
        _ f: AgentQuietReplyFixture, hostIsDrained: @escaping (UUID) -> Bool = { _ in true }
    ) async throws -> (ACPIntegratedAgentModeRunner, ACPAgentSessionController) {
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let harness = await AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            sessionLinkHost: vm, replayTranscript: true
        )
        let runner = ACPIntegratedAgentModeRunner(
            hooks: harness.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier(),
            toolTrackingHooks: .noOp, antigravityHostIsDrained: hostIsDrained
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        return try (runner, ACPAgentSessionController(provider: antigravityReplayProvider(), runRequest: request))
    }

    func testAntigravityTokenReplyThroughRunnerAndBarrier() async throws {
        let quietReplies: [(String, [String])] = [
            ("whole", ["[rp:noop]"]), ("split", ["[rp", ":no", "op]"]), ("outer whitespace", ["\n", "[rp:noop]", " \n"])
        ]
        let ordinaryReplies: [(String, [String])] = [
            ("silent", []), ("partial", ["[rp:no"]), ("twice", ["[rp:noop]", "[rp:noop]"]), ("trailing text", ["[rp:noop]", " All clear."]),
            ("leading text", ["Checked. ", "[rp:noop]"]), ("inner whitespace", ["[rp: noop]"]), ("zero-width space", ["\u{200B}", "[rp:noop]"]),
            ("old token", ["[ack]"])
        ]
        // Each of these happens beside a correct reply, and any one of them makes the turn ordinary.
        let vetoes = [
            "native tool", "host request", "controller", "tracker", "busy host", "retired inventory", "provider", "progress", "task input",
            "first drain", "second drain"
        ]
        let cases = quietReplies.map { ($0.0, $0.1, true) } + ordinaryReplies.map { ($0.0, $0.1, false) } + vetoes.map { ($0, ["[rp:noop]"], false) }
        for (label, reply, quiet) in cases {
            let f = try await AgentQuietReplyFixture(routine: false, agent: .antigravity)
            let vm = await MainActor.run { f.window.agentModeViewModel }
            let session = f.session
            var drained = true
            let (runner, controller) = try await antigravityRunner(f) { _ in drained }
            session.acpController = controller
            session.quietLedger.markRoutineWake(owner: f.owner, wakeID: f.wakeID)
            let runID = try XCTUnwrap(session.runID)
            let placement = session.reserveHostMarkerPlacement()
            try await runner.testSettleQuietReplay(session: session, runID: runID, owner: f.owner, controller: controller) {
                XCTAssertNotNil(session.quietDisplayCandidate, label)
                var updates: [[String: Any]] = [["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Checking"]]]
                if label == "native tool" {
                    updates.append(["sessionUpdate": "tool_call", "toolCallId": "call_7", "name": "read_file", "status": "in_progress"])
                    updates.append(["sessionUpdate": "tool_call_update", "toolCallId": "call_7", "status": "completed"])
                }
                try await stream(updates + reply.map(message), to: f, runner: runner, controller: controller)
                XCTAssertTrue(session.appendAcceptedHostMarker(
                    .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex), placement: placement
                ))
                switch label {
                case "host request":
                    let revision = session.sourceItemsRevision
                    var released = false
                    let previous = session.onQuietDisplayMaskChanged
                    session.onQuietDisplayMaskChanged = { current in
                        released = current.quietDisplayCandidate == nil
                        previous?(current)
                    }
                    session.noteHostToolRequest(runID: UUID())
                    XCTAssertNotNil(session.quietDisplayCandidate, "Another run's request is not this attempt's work")
                    session.noteHostToolRequest(runID: runID)
                    session.onQuietDisplayMaskChanged = previous
                    XCTAssertTrue(released)
                    XCTAssertEqual(session.sourceItemsRevision, revision)
                case "controller":
                    session.acpController = nil
                    session.acpController = controller
                case "tracker": await runner.startToolTracking(for: session, runID: runID, clientNameHint: "antigravity")
                case "busy host": drained = false
                case "retired inventory":
                    await controller.shutdown()
                    XCTAssertEqual(controller.antigravityToolInventory, .uncertain)
                case "provider":
                    session.selectedAgent = .claudeCode
                    session.selectedAgent = .antigravity
                case "progress": _ = session.recordRunProgress(ownership: f.owner, kind: .toolActivity, stage: .running)
                case "task input": session.noteAcceptedTaskInput()
                default: break
                }
                f.endAntigravityTurn()
                // A tool request can still be queued when the turn ends. The first drain runs before
                // the barrier, the second inside it.
                let queueRequest: @AgentSessionActor () throws -> Void = {
                    let tracker = try XCTUnwrap(runner.toolTrackingState.tracker(for: session.tabID, ownership: f.owner, runID: runID))
                    tracker.enqueueEventDeliveryBarrierForTesting { await AgentSessionActor.run { session.noteHostToolRequest(runID: runID) } }
                }
                if label == "first drain" { try queueRequest() }
                if label == "second drain" {
                    runner.onACPSteeringTerminalCut = { _, _, _, _ in
                        do { try queueRequest() } catch { XCTFail("\(error)") }
                    }
                }
            }
            XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: quiet ? 0 : 1), label)
            let rows = session.items.filter { $0.sequenceIndex >= placement.sequenceIndex }
            XCTAssertEqual(rows.first?.id, f.wakeID, label)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, label)
            vm.test_refreshDerivedTranscriptState(session)
            let local = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertEqual(local.workingRows.contains { $0.id == f.wakeID }, !quiet, label)
            if quiet {
                XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), "Existing ordinary conclusion", label)
            }
            await controller.shutdown()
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
                # Token replies around the version-labelled command, title and usage fixture.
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
                    update("agent_message_chunk", content={"type": "text", "text": "Work completed "}, messageId="step-1")
                chunks = ["[rp", ":noop]"] if turn == 2 else ["[rp:noop]"]
                for chunk in chunks:
                    update("agent_message_chunk", messageId="step-2", _meta={"antigravity": {"step": turn}},
                           content={"type": "text", "text": chunk})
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
        let f = try await AgentQuietReplyFixture(routine: false, agent: .antigravity)
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let runService = await vm.test_initializeRunService()
        let runner = runService.testACPRunner
        let ordinaryTurn = try XCTUnwrap(f.session.transcript.turns.last)
        let initialCompletedAt = try XCTUnwrap(f.session.quietLedger.baseline(owner: f.owner)?.local.completedAt)
        var previousWakeIDs: Set<UUID> = []
        for wake in 1 ... 3 {
            if wake > 1 {
                f.beginNextAttempt()
                let prepared = await controller.prepareForNextTurn()
                XCTAssertTrue(prepared)
            }
            let owner = f.owner
            let revision = f.session.sourceItemsRevision
            let baseline = try XCTUnwrap(f.session.quietLedger.baseline(owner: owner))
            XCTAssertEqual(baseline.turnID, ordinaryTurn.id)
            XCTAssertEqual(baseline.sourceRevision, revision)
            XCTAssertEqual(baseline.local.completedAt, initialCompletedAt)
            f.session.acpController = controller
            f.session.quietLedger.recordPhysicalDispatch(owner: owner, wakeID: f.wakeID, routineQuietCheckIn: true, alreadyAcquired: false, sourceRevision: revision)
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
                    XCTAssertTrue(session.deferQuietDisplayForTerminalCommitIfNeeded())
                }
            }
            XCTAssertNotNil(f.session.quietDisplayCandidate)
            await runner.testSettleQuietReplay(session: f.session, runID: runID, owner: owner, controller: controller) {
                await runner.testConsumeQuietEvents(streamed, session: f.session, runID: runID, owner: owner)
                XCTAssertEqual(f.session.quietLedger.firstVeto(owner: owner), wake == 3 ? .assistantText : nil)
            }
            f.session.onSourceItemsChanged = existingSourceCallback
            XCTAssertEqual(eligible, wake != 3)
            if wake == 3 {
                XCTAssertFalse(observedSeal)
                XCTAssertTrue(f.session.items.contains { $0.kind == .assistant && $0.text == "Work completed [rp:noop]" && $0.quietCheckInWakeID == nil })
                XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: f.session), "Work completed [rp:noop]")
                XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
                XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: 3, ordinaryThrough: 3))
                continue
            }
            XCTAssertTrue(observedSeal)
            XCTAssertEqual(f.session.quietLedger.facts, .init(settledThrough: UInt64(wake), ordinaryThrough: 0))
            XCTAssertEqual(f.session.derivedTranscriptSyncState, AgentSessionTranscriptRuntime.syncState(for: f.session))
            XCTAssertEqual(f.session.transcript.turns.last?.retentionTier, .full)
            XCTAssertEqual(f.session.transcript.turns.last?.quietLocal?.completedAt, initialCompletedAt)
            previousWakeIDs.insert(f.wakeID)
            XCTAssertEqual(Set(f.session.items.compactMap(\.quietCheckInWakeID)), previousWakeIDs)
            XCTAssertEqual(f.session.items.filter { $0.quietCheckInWakeID == f.wakeID }.map(\.kind), [.system, .assistant])
            XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: f.session), "Existing ordinary conclusion")
        }
        await controller.shutdown()
    }

    func testAntigravityFiveConsecutiveCyclesAndContaminatedForwardRecovery() async throws {
        let contaminatedReply = "[rp:noop] Wait, I should not have echoed that."
        let f = try await AgentQuietReplyFixture(routine: false, ordinaryRows: [
            .user("Earlier task"),
            .assistant(contaminatedReply)
        ], agent: .antigravity)
        let vm = await MainActor.run { f.window.agentModeViewModel }
        let session = f.session
        let (runner, controller) = try await antigravityRunner(f)
        session.acpController = controller
        func thought(_ text: String) -> [String: Any] {
            ["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": text]]
        }
        var quietWakeIDs: Set<UUID> = []
        for cycle in 1 ... 5 {
            if cycle > 1 {
                vm.test_refreshDerivedTranscriptState(session)
                f.beginNextAttempt()
            }
            session.quietLedger.markRoutineWake(owner: f.owner, wakeID: f.wakeID)
            let runID = try XCTUnwrap(session.runID)
            let placement = session.reserveHostMarkerPlacement()
            let marker = AgentChatItem.laneUpdateAutoWake(
                wakeID: f.wakeID, acceptedAt: Date().addingTimeInterval(cycle.isMultiple(of: 2) ? 1 : -1), sequenceIndex: placement.sequenceIndex
            )
            try await runner.testSettleQuietReplay(session: session, runID: runID, owner: f.owner, controller: controller) {
                // The provider's reply and the accepted marker can land in either order.
                if cycle.isMultiple(of: 2) { XCTAssertTrue(session.appendAcceptedHostMarker(marker, placement: placement)) }
                try await stream([thought("Checking "), thought("status"), message("[rp:noop]")], to: f, runner: runner, controller: controller)
                if !cycle.isMultiple(of: 2) { XCTAssertTrue(session.appendAcceptedHostMarker(marker, placement: placement)) }
                f.endAntigravityTurn()
            }
            quietWakeIDs.insert(f.wakeID)
            XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: UInt64(cycle), ordinaryThrough: 0), "cycle \(cycle)")
            vm.test_refreshDerivedTranscriptState(session)
            let local = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertTrue(local.workingRows.contains { $0.text == contaminatedReply }, "Contaminated ordinary history must stay intact without rewrite")
            XCTAssertFalse(local.workingRows.contains { $0.text == "[rp:noop]" })
            XCTAssertTrue(Set(local.workingRows.map(\.id)).isDisjoint(with: quietWakeIDs))
        }

        // A late callback for an earlier sealed run cannot reopen its seal or poison the next turn.
        let staleOwner = f.owner
        let staleRunID = try XCTUnwrap(session.runID)
        session.noteAcceptedStream(.init(type: "content", text: "late stale delta"), owner: staleOwner)
        XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 5, ordinaryThrough: 0))

        // Real output that mentions the token stays visible and ordinary.
        f.beginNextAttempt()
        session.quietLedger.markRoutineWake(owner: f.owner, wakeID: f.wakeID)
        session.noteAcceptedStream(.init(type: "content", text: "late stale delta"), owner: staleOwner)
        session.noteHostToolRequest(runID: staleRunID)
        XCTAssertNil(session.quietLedger.firstVeto(owner: f.owner))
        let warningRunID = try XCTUnwrap(session.runID)
        session.acpController = controller
        let warningText = "Warning: upstream log mentions [rp:noop] failure."
        try await runner.testSettleQuietReplay(session: session, runID: warningRunID, owner: f.owner, controller: controller) {
            try await stream([message(warningText)], to: f, runner: runner, controller: controller)
            f.endAntigravityTurn()
        }
        XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 6, ordinaryThrough: 6))
        XCTAssertEqual(AgentModeViewModel.latestVisibleAssistantPreview(for: session), warningText)
        await controller.shutdown()
    }

    func testAcknowledgedLaneMarkerDoesNotSplitBufferedAssistantURL() async throws {
        let (h, s, _, _) = await fixture(.antigravity)
        let stream = h.host.test_stream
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

    func testAcceptedMarkerFromClearedChatDoesNotFillReusedSequence() async {
        let (_, session, _, _) = await fixture(.antigravity)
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

    func testRetentionKeepsQuietProofOnlyWhenTheAttemptRowsAreUnchanged() async throws {
        for variant in ["older-row-trimmed", "retired-prefix-marker", "changed-text", "removed-row", "other-reason"] {
            let oldMarker = variant == "retired-prefix-marker"
                ? AgentChatItem.laneUpdateAutoWake(wakeID: UUID(), acceptedAt: Date(), sequenceIndex: 1)
                : nil
            let earlierTurn: [AgentChatItem] = variant == "older-row-trimmed" ? [.user("Earlier request"), .assistant("Earlier conclusion")] : []
            let f = try await AgentQuietReplyFixture(
                ordinaryRows: earlierTurn + [.user("Existing ordinary request")] + (oldMarker.map { [$0] } ?? []) + [.assistant("Existing ordinary conclusion")]
            )
            let placement = f.session.reserveHostMarkerPlacement()
            let key = placement.sequenceIndex
            let reply = try f.appendReply()
            XCTAssertTrue(f.session.appendAcceptedHostMarker(
                .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: key), placement: placement
            ))
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), key)
            var replacement = f.session.items
            switch variant {
            case "older-row-trimmed": replacement.removeFirst()
            case "changed-text":
                let index = try XCTUnwrap(replacement.firstIndex { $0.id == reply })
                replacement[index].text += " changed"
            case "removed-row": replacement.removeAll { $0.id == reply }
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
            let quiet = variant == "older-row-trimmed" || variant == "retired-prefix-marker"
            XCTAssertEqual(f.session.quietLedger.candidateStartKey(owner: f.owner), quiet ? key : nil, variant)
            XCTAssertEqual(f.seal()?.ordinaryThrough, quiet ? 0 : 1, variant)
            let rows = f.session.items.filter { $0.sequenceIndex >= key }
            XCTAssertEqual(rows.first?.id, f.wakeID, variant)
            XCTAssertTrue(rows.allSatisfy { $0.quietCheckInWakeID == (quiet ? f.wakeID : nil) }, variant)
        }
    }

    func testOlderRowRekeyedAcrossAttemptBoundaryInvalidatesWithoutRangeScan() async {
        let (h, s, owner, _) = await fixture()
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
        let (h, s, owner, _) = await fixture()
        s.appendItem(.assistant("[ack]"))
        s.setItemsSilently([], reason: .clearedChat)
        s.nextSequenceIndex = 0 // The existing clear writer, under the same source binding.
        _ = await commit(h, s, owner)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1))
        let next = s.beginRunAttempt(source: "after-clear")
        s.quietLedger.markRoutineWake(owner: next, wakeID: UUID())
        XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: next), "A fresh post-clear allocator range is valid, but still needs the token")
        s.appendItem(.assistant("[ack]"))
        _ = await commit(h, s, next)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 2, ordinaryThrough: 2))
    }

    func testRawClaudeUndeclaredFinishedMessagesAndSilenceRemainOrdinaryAtBarrier() async {
        let cases: [[String]] = [
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success","result":"[rp:noop]"}"#],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[rp:noop]"}"#
            ],
            [
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[rp:noop]"}]}}"#,
                #"{"type":"result","subtype":"success","result":"[rp:noop]"}"#
            ],
            [#"{"type":"system","subtype":"init"}"#, #"{"type":"result","subtype":"success"}"#],
            // A result without its completion subtype is not positively successful metadata.
            [#"{"type":"result","result":"[rp:noop]"}"#]
        ]
        for wire in cases {
            let (h, s, owner, runID) = await fixture()
            var translator = ClaudeSDKNDJSONTranslator(isRepoPromptToolName: { MCPIntegrationHelper.isRepoPromptToolName($0) })
            let events = wire.flatMap { translator.parseNDJSONLine(Data($0.utf8)) }.map { NativeAgentRuntimeEvent.stream($0) }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.test_runtimeHost.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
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
            #"{"type":"result","result":"[rp:noop]"}"#,
            "malformed provider line"
        ] {
            let (h, s, owner, runID) = await fixture()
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
                await controller.test_receiveConfigurationResponseLine(Data(#"{"type":"result","subtype":"success","result":"[rp:noop]"}"#.utf8))
            }
            await controller.shutdown()
            var events: [NativeAgentRuntimeEvent] = []
            for await event in stream {
                events.append(event)
            }
            let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.test_runtimeHost.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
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
        for text in ["[rp:noop]", "prose"] {
            let delta = #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(text)"}}}"#
            await assertClaudeControllerUndeclaredCompletion([start, blockStart, delta, blockStop, stop], expectedTexts: ["[rp:noop]"])
        }
        // Final authoritative replacement follows the same ordinary bubble policy;
        // there is no separate quiet-only message-boundary grammar.
        let prose = #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#
        let ack = #"{"type":"assistant","message":{"id":"two","content":[{"type":"text","text":"[rp:noop]"}]}}"#
        await assertClaudeControllerUndeclaredCompletion([prose, stop, ack, stop], expectedTexts: ["prose", "[rp:noop]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[rp:noop]"])
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
    }

    func testClaudeControllerMalformedMessageStartCannotBorrowFinishedMessageQuietProof() async {
        for message in [#"{}"#, #"{"id":7}"#, #"{"id":""}"#] {
            await assertClaudeControllerUndeclaredCompletion([
                #"{"type":"assistant","message":{"id":"one","content":[{"type":"text","text":"prose"}]}}"#,
                #"{"type":"stream_event","event":{"type":"message_stop"}}"#,
                #"{"type":"stream_event","event":{"type":"message_start","message":\#(message)}}"#
            ], expectedTexts: ["[rp:noop]"], expectsUncertainty: true)
        }
    }

    func testClaudeControllerMalformedAssistantTextValuesRemainOrdinaryBeforeAuthoritativeAck() async {
        for type in ["assistant", "message"] {
            for field in ["", #", "text":null"#, #", "text":42"#] {
                // Interpolate raw JSON fields without coercing invalid values into Strings.
                let block = #"{"type":"text"\#(field)}"#
                await assertClaudeControllerUndeclaredCompletion([
                    #"{"type":"\#(type)","message":{"id":"m","content":[\#(block)]}}"#
                ], expectedTexts: ["[rp:noop]"], expectsUncertainty: true)
            }
        }
    }

    func testClaudeControllerMalformedSuccessfulResultValuesRemainOrdinary() async {
        for value in [#"{"unexpected":"content"}"#, #"["content"]"#, "42", "null", "true"] {
            await assertClaudeControllerUndeclaredCompletion(
                [], expectedTexts: [], finalResultValue: value, expectsUncertainty: true
            )
        }
        // Omitted and well-formed empty output are ordinary completions, not uncertainty.
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: nil)
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: [], finalText: "")
        await assertClaudeControllerUndeclaredCompletion([], expectedTexts: ["[rp:noop]"])
    }

    func testClaudeControllerMalformedKnownDeltaPayloadsRemainOrdinary() async {
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in [nil, "null", "42"] as [String?] {
                let data = value.map { #", "\#(field)":\#($0)"# } ?? ""
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)"\#(data)}}}"#
                ], expectedTexts: ["[rp:noop]"], expectsUncertainty: true)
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
                ], expectedTexts: ["[rp:noop]"], expectsUncertainty: true)
                if type == "thinking" {
                    await assertClaudeControllerUndeclaredCompletion([
                        #"{"type":"assistant","message":{"id":"m","content":[\#(block)]}}"#
                    ], expectedTexts: ["[rp:noop]"], expectsUncertainty: true)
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
            ], expectedTexts: ["[rp:noop]"])
        }
        let start = #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"m","content":[]}}}"#
        for (type, field) in [("text_delta", "text"), ("thinking_delta", "thinking"), ("signature_delta", "signature")] {
            for value in ["", "ordinary streamed prefix"] {
                await assertClaudeControllerUndeclaredCompletion([
                    start, #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"\#(type)","\#(field)":"\#(value)"}}}"#
                ], expectedTexts: ["[rp:noop]"])
            }
        }
        for (type, field) in [("text", "text"), ("thinking", "thinking")] {
            await assertClaudeControllerUndeclaredCompletion([
                start, #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"\#(type)","\#(field)":""}}}"#
            ], expectedTexts: ["[rp:noop]"])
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
            let h = await AgentSessionLinkRunnerHarness(headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() }, replayTranscript: true)
            // ACP's consumer is provider-neutral; use the same supported quiet-ledger fixture as
            // the existing ACP approval test. This does not enable shipped Devin quiet behavior.
            let s = h.makeSession(agent: claude ? .claudeCode : .codexExec)
            await h.host.test_installLiveSession(s)
            let sessionID = UUID()
            let installedBinding = await h.host.test_installPersistentSessionBinding(sessionID: sessionID, on: s)
            let installed = try XCTUnwrap(installedBinding)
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
            let results = [AIStreamResult(type: "usage", text: nil), .init(type: "event", text: "semantic activity"), .init(type: "final_content", text: "[rp:noop]", contentMessageID: "m")]
            let task = Task { @AgentSessionActor in
                if claude {
                    let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.test_runtimeHost.claudeCoordinator, hooks: hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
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
            let replacementBinding = await h.host.test_installPersistentSessionBinding(sessionID: replacesBinding ? UUID() : sessionID, on: s)
            let replacement = try XCTUnwrap(replacementBinding)
            XCTAssertEqual(replacement == installed, !replacesBinding)
            XCTAssertEqual(s.isCurrentRunAttemptForCurrentBinding(owner), !replacesBinding)
            let replacementFacts = s.quietLedger.facts
            let replacementSequence = s.runLifecycle.liveness?.lastAcceptedSequence
            if replacesBinding { XCTAssertNil(s.quietRunFacts(capturedState: .running), "Retired owner is unknown, not freshly ordinary") }
            gate.open()
            let consumedNormalTerminal = await task.value
            if claude { XCTAssertEqual(consumedNormalTerminal, !replacesBinding) }
            XCTAssertEqual(semanticIngressCount, replacesBinding ? 0 : 1, "The real consumer rejects stale events before the semantic VM hook")
            XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), replacesBinding ? [] : ["[rp:noop]"])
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

    @AgentSessionActor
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
        finalText: String? = "[rp:noop]",
        finalResultValue: String? = nil,
        expectsUncertainty: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let (h, s, owner, runID) = await fixture()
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
        let runner = ClaudeIntegratedAgentModeRunner(claudeCoordinator: h.host.test_runtimeHost.claudeCoordinator, hooks: h.hooks, terminalCommitBarrier: AgentRunTerminalCommitBarrier())
        let completed = await runner.testConsumeQuietEvents(events, session: s, runID: runID, owner: owner)
        XCTAssertTrue(completed, file: file, line: line)
        XCTAssertEqual(s.items.filter { $0.kind == .assistant }.map(\.text), expectedTexts, file: file, line: line)
        var notified = 0
        h.onTurnComplete = { notified += 1 }
        let revision = await commit(h, s, owner)
        XCTAssertNotNil(revision, file: file, line: line)
        XCTAssertEqual(notified, 1, file: file, line: line)
        XCTAssertNil(s.activeRunOwnership, file: file, line: line)
        h.host.test_refreshDerivedTranscriptState(s)
        let projection = s.workingTranscriptProjection
        let presentation = AgentTranscriptPresentationSnapshot(
            revision: 1, visibleBlocks: projection.workingBlocks, workingBlocks: projection.workingBlocks,
            visibleRows: projection.workingRows, workingRows: projection.workingRows,
            rowAnchorIndex: projection.rowAnchorIndex, anchorBlockIndex: projection.anchorBlockIndex
        )
        let display = AgentTranscriptProjectionBuilder.maskForLocalDisplay(presentation, archivedBlocks: s.archivedTranscriptSnapshot.blocks, hiddenSourceIDs: s.quietLedger.hiddenSourceIDs)
        XCTAssertEqual(s.quietLedger.facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 1), "\(wire)", file: file, line: line)
        // An ordinary completion keeps its authoritative reply even when the chat hides the acknowledgement.
        let visibleTexts = expectedTexts.filter { $0 != "[rp:noop]" }
        XCTAssertEqual(display.presentation.visibleRows.map(\.text), visibleTexts, "\(wire)", file: file, line: line)
        XCTAssertEqual(s.quietLedger.hiddenSourceIDs.isEmpty, true, file: file, line: line)
    }

    func testSemanticIngressBeforeSuppressionAndStaleCallbackCannotPoisonCurrentOwner() async {
        for type in ["tool_call", "tool_result", "tool_progress", "auth_status", "task_progress", "error", "system", "unclassified"] {
            let (h, s, owner, runID) = await fixture()
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: UUID())
            XCTAssertNotNil(s.quietLedger.candidateStartKey(owner: owner))
            await h.host.test_handleStreamResult(.init(type: type, text: "semantic activity", toolName: "read_file"), session: s, runID: runID, runAttemptID: owner.attemptID)
            XCTAssertNil(s.quietLedger.candidateStartKey(owner: owner), type)
            _ = await commit(h, s, owner)
            XCTAssertEqual(s.quietLedger.facts?.ordinaryThrough, 1)
        }
    }

    func testNaturalIngressDoesNotTraverseRangeUntilPositivelyRoutineTerminalCandidate() async {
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
        let (h, s, owner, runID) = await fixture(.codexExec)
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
            let (_, waiting, waitingOwner, _) = await fixture()
            waiting.runState = state
            waiting.runState = .running
            XCTAssertNil(waiting.quietLedger.candidateStartKey(owner: waitingOwner))
        }
    }

    func testACPConcurrentApprovalEventsPreserveFIFOAndExactCancellation() async {
        let (h, s, owner, runID) = await fixture(.codexExec)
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
                    let (h, s, owner, runID) = await fixture(providerID == .devin ? .devin : .openCode)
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
            let (h, s, owner, runID) = await fixture()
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

extension AgentQuietCheckInLifecycleTests {
    /// One whole routine wake: the lines Claude Code writes around an ordinary reply go through the
    /// real controller, runner, tool tracker and terminal barrier to the rows the user sees.
    func testOrdinaryClaudeTurnWithRoutineTelemetryIsHidden() async throws {
        let token = AgentQuietCheckInMode.token
        let cases: [(label: String, extra: [String], reply: String, quiet: Bool, kind: String?)] = [
            ("ordinary", [], token, true, nil),
            ("unknown message", [#"{"type":"system","subtype":"future_metadata","note":"private"}"#], token, false, "system/future_metadata"),
            ("unknown lifecycle state", [#"{"type":"command_lifecycle","command_uuid":"INPUT","state":"future"}"#], token, false, "command_lifecycle"),
            ("compaction outcome", [#"{"type":"system","subtype":"status","status":null,"compact_result":"failed"}"#], token, false, "system/status"),
            (
                "background task", [#"{"type":"system","subtype":"task_started","task_id":"t","description":"private"}"#], token, false,
                "Suppressed_provider_activity:system/task_started"
            ),
            (
                "telemetry with text", [#"{"type":"system","subtype":"commands_changed","commands":[],"message":"Restart to finish"}"#], token, false,
                "system/commands_changed"
            ),
            ("tool use", [
                #"{"type":"assistant","message":{"id":"tool","content":[{"type":"tool_use","id":"toolu_1","name":"Read","input":{}}]}}"#,
                #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"text"}]}}"#
            ], token, false, nil),
            ("other text", [], token + " All clear.", false, nil)
        ]
        for (label, extra, reply, quiet, kind) in cases {
            let f = try await AgentQuietReplyFixture()
            let session = f.session
            let vm = await MainActor.run { f.window.agentModeViewModel }
            let runID = try XCTUnwrap(session.runID)
            await vm.test_runtimeHost.claudeCoordinator.ensureClaudeToolTrackingIfNeeded(for: session, runID: runID)
            let placement = session.reserveHostMarkerPlacement()
            XCTAssertTrue(session.appendAcceptedHostMarker(
                .laneUpdateAutoWake(wakeID: f.wakeID, acceptedAt: Date(), sequenceIndex: placement.sequenceIndex), placement: placement
            ))

            let controller = ClaudeNativeProcessSessionController(
                host: ClaudeNativeSessionAppHost(),
                runID: runID, tabID: session.tabID, windowID: -1, workspacePath: nil,
                config: .agentMode(commandName: "/usr/bin/false")
            )
            await controller.test_installConfigurationTransport(write: { _ in })
            let stream = await controller.events
            guard case let .applied(proof) = try await controller.applyModelAndEffortWithProof(model: nil, effortLevel: nil) else {
                return XCTFail("Expected configuration proof")
            }
            let initLine = #"{"type":"system","subtype":"init","session_id":"s","claude_code_version":"2.1.357","capabilities":["msg_lifecycle_v1"]}"#
            await controller.test_receiveConfigurationResponseLine(Data(initLine.utf8))
            let input = try await controller.sendUserMessage("Routine check-in", configuration: proof)
            session.claudeExpectedTurnIDs.insert(input)
            let wire = [
                #"{"type":"command_lifecycle","command_uuid":"INPUT","state":"queued"}"#,
                initLine,
                #"{"type":"command_lifecycle","command_uuid":"INPUT","state":"started"}"#,
                #"{"type":"command_lifecycle","command_uuid":"INPUT","state":"completed"}"#,
                #"{"type":"system","subtype":"status","status":null}"#,
                #"{"type":"system","subtype":"commands_changed","commands":[]}"#
            ] + extra + [
                #"{"type":"system","subtype":"thinking_tokens","estimated_tokens":40,"estimated_tokens_delta":40,"user_message_uuid":"INPUT"}"#,
                #"{"type":"assistant","user_message_uuid":"INPUT","message":{"id":"m","content":[{"type":"thinking","thinking":"Nothing changed.","signature":"x"}]}}"#,
                #"{"type":"assistant","message":{"id":"m","content":[{"type":"text","text":"\#(reply)"}]}}"#,
                #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"#,
                #"{"type":"result","subtype":"success","result":"\#(reply)","stop_reason":"end_turn","user_message_uuid":"INPUT"}"#
            ]
            for line in wire {
                await controller.test_receiveConfigurationResponseLine(Data(line.replacingOccurrences(of: "INPUT", with: input.uuidString).utf8))
            }
            await controller.shutdown()

            var refusedKind: String?
            session.test_beforeQuietMetadataSeal = { refusedKind = session.quietLedger.firstVetoKind(owner: f.owner) }
            let revision = await vm.test_consumeClaudeTerminalEvents(stream, session: session, runID: runID, owner: f.owner)
            session.test_beforeQuietMetadataSeal = nil
            await vm.test_runtimeHost.claudeCoordinator.testToolTrackingHandler(for: session).stopTracking(for: session)

            XCTAssertNotNil(revision, label)
            XCTAssertEqual(refusedKind, kind, "\(label): the log names the message type and nothing else")
            XCTAssertEqual(session.quietLedger.facts, .init(settledThrough: 1, ordinaryThrough: quiet ? 0 : 1), label)
            let replies = session.items.filter { $0.sequenceIndex >= placement.sequenceIndex && $0.kind == .assistant }
            XCTAssertEqual(replies.map(\.text), [reply], label)
            XCTAssertEqual(replies.first?.quietCheckInWakeID, quiet ? f.wakeID : nil, label)
            XCTAssertEqual(session.items.contains { $0.kind == .system && $0.text == "Restart to finish" }, label == "telemetry with text", label)
            vm.test_refreshDerivedTranscriptState(session)
            let shown = AgentTranscriptProjectionBuilder.build(from: session.transcript, excludingQuiet: true)
            XCTAssertEqual(shown.workingRows.contains { $0.id == f.wakeID }, !quiet, label)
            XCTAssertEqual(shown.workingRows.contains { $0.text == reply }, reply != token, label)
        }
    }

    /// Quiet check-in accounting (`[rp:noop]`) finishes while main is blocked.
    func testOffMainQuietCheckInAccountingWhileMainThreadIsBlocked() async throws {
        try XCTSkipUnless(AgentSessionActor.isRunningOffMain, "This launch runs sessions on the main thread")

        let harness = await AgentSessionLinkRunnerHarness(
            headlessProviderFactory: { _, _ in AgentSessionLinkCapturingHeadlessProvider() },
            replayTranscript: true
        )
        let s = harness.makeSession(agent: .claudeCode)
        defer { s.saveDebounceTask?.cancel() }
        s.appendItem(.user("Existing ordinary request", sequenceIndex: 0))
        s.appendItem(.assistant("Existing ordinary conclusion", sequenceIndex: 1))
        s.runState = .completed
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: s, reason: .liveMutation)
        let runID = UUID()
        s.runLifecycle.installRunID(runID)
        let owner = s.beginRunAttempt(source: "quiet-replay")
        s.runState = .running
        s.quietLedger.markRoutineWake(owner: owner, wakeID: UUID())
        let token = AgentQuietCheckInMode.token
        s.appendItem(.assistant(token, sequenceIndex: s.nextSequenceIndex))
        s.quietLedger.noteAssistantMessage(owner: owner, text: token)

        let facts = await Task.detached(priority: .userInitiated) {
            let releaseMain = DispatchSemaphore(value: 0)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                    XCTAssertEqual(releaseMain.wait(timeout: .now() + 10), .success, "The work needed the main thread")
                }
            }
            defer { releaseMain.signal() }

            _ = await self.commit(harness, s, owner, normal: true)
            return await s.quietLedger.facts
        }.value

        XCTAssertEqual(facts, AgentRunQuietFacts(settledThrough: 1, ordinaryThrough: 0))
    }
}
