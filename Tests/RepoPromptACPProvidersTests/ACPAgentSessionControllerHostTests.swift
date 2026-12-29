import Darwin
import Foundation
import os
@testable import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptProcess
import XCTest

private let ownServer = RepoPromptMCPServerConfiguration.defaultServerName

private func collectACPEvents(
    _ stream: AsyncStream<NormalizedAgentRuntimeEvent>,
    firstEvent: XCTestExpectation,
    terminal: XCTestExpectation? = nil
) -> Task<[NormalizedAgentRuntimeEvent], Never> {
    Task {
        var events: [NormalizedAgentRuntimeEvent] = []
        for await event in stream {
            events.append(event)
            if events.count == 1 { firstEvent.fulfill() }
            if case .terminal = event { terminal?.fulfill() }
        }
        return events
    }
}

final class ACPAgentSessionControllerHostTests: XCTestCase {
    func testACPBootstrapRefusesDevinNewAndColdResumeWithoutFixtureOptIn() async throws {
        for resumeID in [nil, "persisted-devin-session"] as [String?] {
            let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ACPRefusal-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }
            let recordURL = workspace.appendingPathComponent("requests.jsonl")
            let script = workspace.appendingPathComponent("server.py")
            try "import os\nopen(os.environ['OBS_FILE'], 'w').write('launched')\n".write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(providerID: .devin, script: script.path, observations: recordURL.path)
            let request = ACPRunRequest(agentKind: .devin, modelString: nil, workspacePath: workspace.path, resumeSessionID: resumeID, attachments: [], taskLabelKind: nil)
            let host = RecordingHost()
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host)
            let expectedMode: ACPSessionConfiguration.Mode = resumeID.map { .load(existingSessionID: $0) } ?? .new
            XCTAssertEqual(host.initialSessionConfiguration()?.mode, expectedMode)
            XCTAssertEqual(host.initialSessionConfiguration()?.workingDirectory, workspace.path)
            do {
                _ = try await controller.bootstrap()
                XCTFail("Discovery and cold resume must fail closed without an explicit fixture permit")
            } catch {
                XCTAssertTrue(error is ProviderProcessLaunchPolicy.Refusal, "Unexpected refusal: \(error)")
            }
            let identity = await controller.currentProviderSessionIdentity()
            XCTAssertNil(identity.runtimeSessionID)
            XCTAssertEqual(identity.loadSessionID, resumeID)
            await controller.shutdown()
            XCTAssertFalse(FileManager.default.fileExists(atPath: recordURL.path), "Refusal must precede ACP initialization")
        }
    }

    @MainActor
    func testAntigravityBootstrapRefusesYoloRevokedDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: false)
    }

    @MainActor
    func testAntigravityBootstrapCannotSpawnAfterShutdownDuringEnvironmentResolution() async throws {
        try await assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: true)
    }

    @MainActor
    private func assertAntigravityDoesNotSpawnAfterLaunchSuspension(shutdown: Bool) async throws {
        let entered = expectation(description: "bootstrap is resolving the launch environment")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        let host = RecordingHost(beforeFilter: {
            entered.fulfill()
            for await _ in release {
                break
            }
        })
        let provider = FixtureProvider(providerID: .antigravity, script: "/dev/null", observations: "/dev/null")
        let request = ACPRunRequest(
            agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil,
            attachments: [], taskLabelKind: nil, autoApproveAllToolPermissions: true
        )
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
        var yoloEnabled = true
        let bootstrap = Task {
            try await controller.bootstrap(permitsLaunch: { yoloEnabled == request.autoApproveAllToolPermissions })
        }
        await fulfillment(of: [entered], timeout: 5)
        if shutdown {
            await controller.shutdown()
        } else {
            yoloEnabled = false
        }
        continuation.finish()
        switch await bootstrap.result {
        case .success:
            XCTFail("Bootstrap must stop before launching the stale request")
        case let .failure(error):
            XCTAssertTrue(error is CancellationError, "Expected launch refusal, got \(error)")
        }
        XCTAssertFalse(host.events().contains("register"), "A refused launch must not spawn or register a process")
        await controller.shutdown()
    }

    #if DEBUG
        private func observationController(dropNormalizedEvents: Bool) throws -> ACPAgentSessionController {
            let provider: any ACPAgentProvider = if dropNormalizedEvents {
                FixtureProvider(providerID: .antigravity, script: "/dev/null", observations: "/dev/null")
            } else {
                AntigravityACPAgentProvider(
                    executablePath: "/dev/null", harnessPath: nil, installedRuntime: { nil },
                    prepareSessionHome: { URL(fileURLWithPath: "/dev/null") },
                    toolNames: ACPToolNameResolution(
                        isRepoPromptServerIdentifier: { $0 == ownServer },
                        canonicalRepoPromptToolName: { $0 == "mcp__\(ownServer)__read_file" ? "read_file" : nil },
                        isRepoPromptToolNameWithServerPrefix: { $0.hasPrefix("mcp__\(ownServer)__") }
                    )
                )
            }
            let request = ACPRunRequest(
                agentKind: .antigravity, modelString: nil, workspacePath: nil,
                resumeSessionID: nil, attachments: [], taskLabelKind: nil
            )
            return try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost())
        }

        /// Synthetic protocol frames, not a qualification of an installed provider version.
        private func observe(
            _ updates: [[String: Any]], session: String? = "current", replay: Bool = false,
            active: Bool = true, drop: Bool = false
        ) async throws -> (rows: [AIStreamResult], inventory: ACPAgentSessionController.ToolInventory) {
            let controller = try observationController(dropNormalizedEvents: drop)
            let packets = updates.map { update -> (String, [String: Any]) in
                var params: [String: Any] = ["update": update]
                params["sessionId"] = session
                return ("session/update", params)
            }
            let events = await controller.test_replayQuietNotifications(packets, sessionID: "current", loadReplay: replay, activePrompt: active)
            return (events.compactMap { event in
                guard case let .stream(result) = event else { return nil }
                return result
            }, controller.antigravityToolInventory)
        }

        private var toolCall: [String: Any] {
            ["sessionUpdate": "tool_call", "toolCallId": "one", "name": "mcp_\(ownServer)_read_file", "status": "in_progress"]
        }

        private func toolUpdate(_ status: String, id: String = "one") -> [String: Any] {
            ["sessionUpdate": "tool_call_update", "toolCallId": id, "status": status]
        }

        /// A sparse update can normalize to nothing, so the evidence comes from the raw frame.
        func testEveryRawAntigravityToolUpdateIsReportedEvenWhenNoRowSurvives() async throws {
            let updates: [[String: Any]] = [
                toolCall, toolUpdate("pending"), toolUpdate("future_status"), ["sessionUpdate": "tool_call_update"],
                ["sessionUpdate": "usage_update", "toolCallId": "hidden"], toolUpdate("completed")
            ]
            for drop in [false, true] {
                let (rows, _) = try await observe(updates, drop: drop)
                XCTAssertEqual(rows.compactMap(\.antigravityQuietEvidence), Array(repeating: .rejectedTool, count: updates.count))
                XCTAssertTrue(rows.filter { $0.antigravityQuietEvidence != nil }.allSatisfy { $0.type == "event" && $0.text == nil && $0.toolInvocationID == nil })
                XCTAssertEqual(rows.contains { $0.type == "tool_call" }, !drop)
            }
        }

        func testAntigravityTelemetryStaysNeutralWithNewFieldsButUnknownUpdatesDoNot() async throws {
            let meta: [String: Any] = ["antigravity": ["future": 1]]
            let text: [String: Any] = ["type": "text", "text": "[rp:noop]", "_meta": meta]
            let neutral: [[String: Any]] = [
                ["sessionUpdate": "usage_update", "used": 7, "size": 100, "_meta": meta, "future": true],
                ["sessionUpdate": "usage_update", "used": 7, "size": 100, "cost": ["amount": 0.5, "currency": "USD"]],
                ["sessionUpdate": "usage_update", "used": 7, "size": 100, "cost": NSNull(), "error": NSNull()],
                ["sessionUpdate": "session_info_update", "title": "Title", "future": ["nested": 1]],
                ["sessionUpdate": "available_commands_update", "availableCommands": [["name": "a"]], "future": 1],
                ["sessionUpdate": "agent_thought_chunk", "content": text, "_meta": meta],
                ["sessionUpdate": "agent_message_chunk", "content": text, "messageId": "m", "_meta": meta]
            ]
            let quiet = try await observe(neutral)
            XCTAssertTrue(quiet.rows.compactMap(\.antigravityQuietEvidence).allSatisfy { $0 == .sessionInfo })
            XCTAssertEqual(quiet.rows.filter { $0.type == "content" }.map(\.text), ["[rp:noop]"])
            let rejected: [[String: Any]] = [
                ["sessionUpdate": "future_update"], ["sessionUpdate": 7], ["sessionUpdate": "plan", "entries": [String]()],
                ["sessionUpdate": "usage_update", "used": 1, "content": ["type": "text", "text": "Work done"]],
                ["sessionUpdate": "usage_update", "used": 1, "future": [["note": "Work done"]]],
                ["sessionUpdate": "usage_update", "used": 1, "future": ["sessionUpdate": "Work done"]],
                ["sessionUpdate": "usage_update", "used": 1, "error": ["code": 500]],
                ["sessionUpdate": "usage_update", "used": "1"], ["sessionUpdate": "usage_update", "used": 1, "size": true],
                ["sessionUpdate": "usage_update", "used": 1, "cost": "free"], ["sessionUpdate": "usage_update"],
                ["sessionUpdate": "usage_update", "used": 1, "cost": ["amount": 1, "currency": "USD", "message": "Work done"]],
                ["sessionUpdate": "session_info_update", "title": 7],
                ["sessionUpdate": "session_info_update", "title": "Title", "message": "Work done"],
                ["sessionUpdate": "available_commands_update", "availableCommands": "none"],
                ["sessionUpdate": "available_commands_update", "availableCommands": [[String: Any]](), "error": true],
                ["sessionUpdate": "config_option_update", "configOptions": [[String: Any]](), "content": "Work done"],
                ["sessionUpdate": "agent_message_chunk", "content": text, "future": 1],
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "image", "data": ""]]
            ]
            for update in rejected {
                let (rows, _) = try await observe([update])
                XCTAssertEqual(rows.compactMap(\.antigravityQuietEvidence), [.rejectedUpdate], "\(update)")
            }
        }

        /// Normalization drops these lists whole, so each entry has to be plain telemetry.
        func testAntigravityCommandAndConfigEntriesCannotHideTextOrErrors() async throws {
            func commands(_ entry: [String: Any]) -> [String: Any] {
                ["sessionUpdate": "available_commands_update", "availableCommands": [["name": "a"], entry]]
            }
            func config(_ fields: [String: Any]) -> [String: Any] {
                let option: [String: Any] = [
                    "id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "m",
                    "options": [["value": "m", "name": "M"]]
                ]
                return ["sessionUpdate": "config_option_update", "configOptions": [option.merging(fields) { _, new in new }]]
            }
            let error: [String: Any] = ["code": 500]
            let neutral = [
                commands(["name": "b", "description": "B", "input": ["hint": "path"], "future": 1, "_meta": ["note": "x"]]),
                commands(["name": "b", "input": NSNull()]),
                config(["future": ["nested": true]]),
                config(["type": "boolean", "currentValue": true, "options": NSNull()]),
                config(["options": [["group": "g", "name": "G", "options": [["value": "m", "name": "M", "description": "M"]]]]])
            ]
            let quiet = try await observe(neutral)
            XCTAssertTrue(quiet.rows.isEmpty, "\(quiet.rows)")
            let rejected = [
                commands(["name": 7, "error": error]), commands(["name": 7]), commands([:]),
                commands(["name": "b", "error": error]), commands(["name": "b", "message": "Work done"]),
                commands(["name": "b", "description": 7]), commands(["name": "b", "input": "path"]),
                commands(["name": "b", "input": ["hint": 7]]),
                commands(["name": "b", "isError": true]), commands(["name": "b", "future": ["toolCall": [String: Any]()]]),
                commands(["name": "b", "input": ["hint": "path", "rawInput": [String: Any]()]]),
                config(["options": [["value": "m", "toolCall": [String: Any]()]]]),
                config(["currentValue": true]), config(["type": "boolean", "currentValue": "yes"]),
                config(["type": "boolean", "currentValue": NSNumber(value: 1)]), config(["type": "future"]),
                commands(["name": "b", "input": ["hint": "path", "error": error]]),
                commands(["name": "b", "sessionUpdate": "Work done"]),
                config(["id": 7]), config(["error": error]), config(["message": "Work done"]),
                config(["name": 7]), config(["currentValue": ["text": "Work done"]]), config(["options": "m"]),
                config(["options": [["value": "m", "error": error]]]), config(["options": [["name": "M"]]]),
                config(["options": [["group": "g", "options": [["value": "m", "text": "Work done"]]]]])
            ]
            for update in rejected {
                let (rows, _) = try await observe([update])
                XCTAssertEqual(rows.compactMap(\.antigravityQuietEvidence), [.rejectedUpdate], "\(update)")
            }
        }

        func testAntigravityLoadReplayTracksToolsByExactIDWithoutLiveEvidence() async throws {
            var call = toolCall
            call["toolCallId"] = "é"
            for (id, balanced) in [("é", true), ("e\u{301}", false)] {
                let replay = try await observe([call, toolUpdate("completed", id: id)], replay: true)
                XCTAssertTrue(replay.rows.isEmpty)
                XCTAssertEqual(replay.inventory, balanced ? .empty : .open)
            }
            let malformed = try await observe([call, ["sessionUpdate": "tool_call_update", "status": "completed"]], replay: true)
            XCTAssertTrue(malformed.rows.isEmpty)
            XCTAssertEqual(malformed.inventory, .uncertain)
        }

        func testAntigravityUpdatesFromForeignOrMissingSessionsAreReportedOnlyDuringAPrompt() async throws {
            let usage: [String: Any] = ["sessionUpdate": "usage_update", "used": 7, "size": 100]
            for session: String? in ["other", nil] {
                let observed = try await observe([toolCall, usage], session: session)
                XCTAssertEqual(observed.rows.compactMap(\.antigravityQuietEvidence), [.rejectedTool, .rejectedUpdate])
            }
            let inactive = try await observe([toolCall], active: false)
            XCTAssertTrue(inactive.rows.compactMap(\.antigravityQuietEvidence).isEmpty)
            XCTAssertEqual(inactive.inventory, .open)
        }

        func testAntigravityLateOrForeignRepliesCannotReachNextConsumer() async throws {
            let message: [String: Any] = ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "late"]]
            let foreign = try await observe([message, toolCall], session: "other")
            let late = try await observe([message, toolCall], active: false)
            for rows in [foreign.rows, late.rows] {
                XCTAssertFalse(rows.contains { ["content", "tool_call"].contains($0.type) })
            }
            let current = try await observe([message, toolCall])
            XCTAssertTrue(current.rows.contains { $0.text == "late" })
            XCTAssertTrue(current.rows.contains { $0.type == "tool_call" })
        }

        func testDroppedAntigravityMessageIsReportedWithoutDuplicatingDeliveredText() async throws {
            let messages: [[String: Any]] = [
                ["sessionUpdate": "agent_message_chunk", "content": ""],
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": " \n"]],
                ["sessionUpdate": "agent_message_chunk", "content": [["type": "text", "text": ""], ["type": "text", "text": "\u{200B}"]]]
            ]
            let dropped = try await observe(messages, drop: true)
            XCTAssertEqual(dropped.rows.compactMap(\.antigravityQuietEvidence), [.rejectedUpdate, .rejectedUpdate])
            let delivered = try await observe(messages)
            XCTAssertEqual(delivered.rows.map(\.text), [" \n", "\u{200B}"])
            XCTAssertTrue(delivered.rows.compactMap(\.antigravityQuietEvidence).isEmpty)
        }
    #endif

    func testAntigravityLoadReplayPreservesOnlyCertainEmptyInventoryAcrossPrompts() async throws {
        for variant in [
            "balanced", "unclosed", "unicode", "malformed", "overflow", "foreign", "fallback", "missing-discriminator",
            "invalid-discriminator", "unknown-update", "missing-session-id", "invalid-session-id", "invalid-status", "malformed-envelope",
            "mode-update", "contradictory-mode-update", "running-aliases", "duplicate-at-cap", "cross-turn"
        ] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityReplay-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = directory.appendingPathComponent("server.py")
            try #"""
            import json, sys
            variant = "\#(variant)"
            turn = 0
            def send(**frame):
                print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
            def update(session, **fields):
                send(method="session/update", params={"sessionId": session, "update": fields})
            for line in sys.stdin:
                request = json.loads(line)
                method = request.get("method")
                if "id" not in request:
                    continue
                id = request["id"]
                if method == "initialize":
                    send(id=id, result={"agentCapabilities": {"loadSession": True}})
                elif method == "session/load":
                    session = "foreign" if variant == "foreign" else "restored"
                    count = 257 if variant == "overflow" else 256 if variant == "duplicate-at-cap" else 4 if variant == "running-aliases" else 1
                    for index in range(count):
                        status = ("in_progress", "inprogress", "in-progress", "running")[index] if variant == "running-aliases" else "in_progress"
                        update(session, sessionUpdate="tool_call", toolCallId=str(index), status=status)
                    if variant == "unicode":
                        update(session, sessionUpdate="tool_call", toolCallId="\u00e9", status="running")
                        update(session, sessionUpdate="tool_call_update", toolCallId="e\u0301", status="completed")
                    if variant == "duplicate-at-cap":
                        update(session, sessionUpdate="tool_call_update", toolCallId="0", status="running")
                    if variant in ("mode-update", "contradictory-mode-update"):
                        fields = {"sessionUpdate": "current_mode_update", "currentModeId": "default"}
                        if variant == "contradictory-mode-update":
                            fields["toolCallId"] = "unexpected"
                        update(session, **fields)
                    if variant not in ("unclosed", "fallback"):
                        for index in range(count):
                            update(session, sessionUpdate="tool_call_update", toolCallId=str(index), status="completed")
                    if variant in ("malformed", "fallback"):
                        update(session, sessionUpdate="tool_call_update", status="completed")
                    if variant == "missing-discriminator":
                        update(session, status="in_progress")
                    if variant == "invalid-discriminator":
                        update(session, sessionUpdate=7, status="in_progress")
                    if variant == "unknown-update":
                        update(session, sessionUpdate="future_update", status="in_progress")
                    if variant in ("missing-session-id", "invalid-session-id"):
                        params = {"update": {"sessionUpdate": "tool_call_update", "toolCallId": "0", "status": "completed"}}
                        if variant == "invalid-session-id":
                            params["sessionId"] = 7
                        send(method="session/update", params=params)
                    if variant == "invalid-status":
                        update(session, sessionUpdate="tool_call_update", toolCallId="0", status=7)
                    if variant == "malformed-envelope":
                        send(method="session/update", params={"sessionId": session, "update": "malformed"})
                    if variant == "fallback":
                        send(id=id, error={"code": -32602, "message": "Session not found"})
                    else:
                        send(id=id, result={})
                elif method == "session/new":
                    send(id=id, result={"sessionId": "fresh"})
                elif method == "session/prompt":
                    turn += 1
                    if variant == "cross-turn":
                        if turn == 1:
                            update("restored", sessionUpdate="tool_call", toolCallId="live", status="running")
                        elif turn == 2:
                            update("restored", sessionUpdate="tool_call_update", toolCallId="live", status="completed")
                        update("restored", sessionUpdate="agent_message_chunk", content={"type": "text", "text": "[rp:noop]"})
                    send(id=id, result={"stopReason": "end_turn"})
                else:
                    send(id=id, result={})
            """#.write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(providerID: .antigravity, script: script.path, observations: directory.path)
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: "restored", attachments: [], taskLabelKind: nil)
            let host = RecordingHost(expectsManualPermission: variant == "balanced")
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
            do {
                let bootstrap = try await controller.bootstrap()
                XCTAssertEqual(bootstrap.didFallbackToNewSessionAfterLoadFailure, variant == "fallback", variant)
                let expectedUncertain = !["balanced", "unclosed", "unicode", "fallback", "mode-update", "running-aliases", "duplicate-at-cap", "cross-turn"].contains(variant)
                XCTAssertEqual(controller.antigravityToolInventory == .uncertain, expectedUncertain, "\(variant) after bootstrap")
                for turn in 1 ... (variant == "cross-turn" ? 3 : 2) {
                    if turn > 1 {
                        let prepared = await controller.prepareForNextTurn()
                        XCTAssertTrue(prepared, variant)
                    }
                    let stream = await controller.currentEventsStream()
                    // Pause the reconnect caller between the actor probe and its final
                    // synchronous admission. A whole prompt can run in that interval.
                    let priorClaim = await controller.claimIdleRetirement()
                    let busy = expectedUncertain || ["unclosed", "unicode"].contains(variant) || (variant == "cross-turn" && turn == 2)
                    XCTAssertEqual(priorClaim == nil, busy, "\(variant), turn \(turn)")
                    try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Routine wake")) {
                        let duringPrompt = await controller.claimIdleRetirement()
                        XCTAssertNil(duringPrompt, "An acknowledged prompt has not reached terminal settlement yet")
                    }
                    if let priorClaim { XCTAssertFalse(priorClaim.commit(), "A new prompt superseded the idle probe") }
                    var evidence: [AIStreamResult.AntigravityQuietEvidence] = []
                    for await event in stream {
                        if case let .stream(result) = event, let quiet = result.antigravityQuietEvidence {
                            evidence.append(quiet)
                        }
                        if case .terminal = event {
                            break
                        }
                    }
                    let expectedIdle = ["balanced", "fallback", "mode-update", "running-aliases", "duplicate-at-cap"].contains(variant)
                        || (variant == "cross-turn" && turn == 3)
                    XCTAssertEqual(evidence.contains(.idleStartEndTurn), expectedIdle, "\(variant), turn \(turn)")
                    XCTAssertEqual(controller.antigravityToolInventory == .uncertain, expectedUncertain, "\(variant), turn \(turn)")
                }
                if variant == "balanced" {
                    let pending = await controller.claimIdleRetirement()
                    let claim = try XCTUnwrap(pending)
                    await controller.handlePermissionRequest(id: .int(42), params: [
                        "sessionId": "restored", "toolCall": ["toolCallId": "late", "status": "completed"]
                    ])
                    XCTAssertFalse(claim.commit())
                    XCTAssertEqual(controller.antigravityToolInventory, .empty)
                    let blocked = await controller.claimIdleRetirement()
                    XCTAssertNil(blocked, "The pending permission alone must block retirement after end_turn")
                    let permissions = await controller.permissionStorageKeyByApprovalID.count
                    XCTAssertEqual(permissions, 1)
                    await controller.cancelPendingPermissionRequestsLocally()
                    let fresh = await controller.claimIdleRetirement()
                    XCTAssertTrue(try XCTUnwrap(fresh).commit())
                    let prepared = await controller.prepareForNextTurn()
                    XCTAssertFalse(prepared, "A committed claim must exclude work before shutdown starts")
                }
                await controller.shutdown()
            } catch {
                await controller.shutdown()
                throw error
            }
        }
    }

    func testAntigravitySteeringKeepsTheSuccessorRunningAcrossTheEarlierPromptResponse() async throws {
        try await exerciseAntigravitySteering(stop: false)
    }

    func testAntigravityStopCancelsAfterOverlappingSteering() async throws {
        try await exerciseAntigravitySteering(stop: true)
    }

    func testAntigravitySuccessorSettlesWhenTheEarlierPromptNeverReplies() async throws {
        try await exerciseAntigravitySteering(stop: false, omitEarlierResponse: true)
    }

    func testAntigravityTransportExitDuringAcknowledgmentDoesNotEmitSuccess() async throws {
        try await exerciseAntigravitySteering(stop: false, exitDuringAcknowledgment: true)
    }

    func testAntigravityMultipleOverlappingSteersRetireAllSupersededPromptsOnFinalCompletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityMultiSteer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-multisteer-fixture")
        try #"""
        #!/usr/bin/python3
        import json, sys
        prompts = []
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "fixture", "update": {"sessionUpdate": kind, **fields}})
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "session/new":
                send(id=request_id, result={"sessionId": "fixture"})
            elif method is None:
                continue  # response to a permission request
            elif method == "session/prompt":
                prompts.append(request_id)
                ordinal = len(prompts)
                if ordinal == 1:
                    update("tool_call", toolCallId="timer", name="schedule", title="Timer", status="in_progress")
                elif ordinal == 2:
                    update("agent_message_chunk", content={"type": "text", "text": "ACK1"})
                elif ordinal == 3:
                    update("agent_message_chunk", content={"type": "text", "text": "ACK2"})
                elif ordinal == 4:
                    update("agent_message_chunk", content={"type": "text", "text": "ACK3"})
                    update("tool_call_update", toolCallId="timer", name="schedule", status="completed", rawOutput="DONE")
                    update("agent_message_chunk", content={"type": "text", "text": "DONE"})
                    # Reply only to the final prompt; earlier prompts 1-3 remain un-replied.
                    send(id=request_id, result={"stopReason": "end_turn"})
            elif request_id is not None:
                send(id=request_id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AntigravityACPAgentProvider(
            executablePath: script.path, harnessPath: nil, installedRuntime: { nil }, prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ), includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let host = RecordingHost(expectsManualPermission: true)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Initial prompt started")
            let terminal = XCTestExpectation(description: "Final prompt terminal")
            let finalAck = XCTestExpectation(description: "Final prompt acknowledged before terminal")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent, terminal: terminal)

            let first = Task {
                try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Start timer"))
            }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Initial prompt did not emit tool call")
                await controller.shutdown()
                return
            }

            // An ordinary interactive steer can supersede the first prompt while its permission is pending.
            await controller.handlePermissionRequest(id: .int(901), params: [
                "sessionId": "fixture", "toolCall": ["toolCallId": "timer", "status": "in_progress"]
            ])
            let steer1Written = XCTestExpectation(description: "Steer 1 written")
            let receipt1 = ACPAgentSessionController.PromptWriteReceipt { steer1Written.fulfill() }
            let second = Task {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Steer 1"),
                    writeReceipt: receipt1, steeringActivePrompt: true
                )
            }
            guard await XCTWaiter.fulfillment(of: [steer1Written], timeout: 15) == .completed else {
                XCTFail("Steer 1 did not write")
                await controller.shutdown()
                return
            }

            // The first prompt is still live. A connected Map send must not pass its approval.
            let blocked = ACPAgentSessionController.PromptWriteReceipt(requiresNoPendingPermission: true)
            do {
                try await controller.preparePromptWrite(
                    .init(turnID: UUID(), overlaps: true, receipt: blocked, replacementToken: nil), requestKey: "blocked"
                )
                XCTFail("Admitted a write past an earlier prompt's permission")
                await controller.shutdown()
                return
            } catch {
                XCTAssertFalse(blocked.hasWriteAdmission)
            }
            await controller.cancelPendingPermissionRequestsLocally()
            // A pending request for a different session does not block this one.
            await controller.handlePermissionRequest(id: .int(902), params: [
                "sessionId": "other", "toolCall": ["toolCallId": "foreign", "status": "in_progress"]
            ])
            let steer2Written = XCTestExpectation(description: "Steer 2 written")
            let receipt2 = ACPAgentSessionController.PromptWriteReceipt(requiresNoPendingPermission: true) { steer2Written.fulfill() }
            let third = Task {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Steer 2"),
                    writeReceipt: receipt2, steeringActivePrompt: true
                )
            }
            guard await XCTWaiter.fulfillment(of: [steer2Written], timeout: 15) == .completed else {
                XCTFail("Steer 2 did not write")
                await controller.shutdown()
                return
            }

            await controller.cancelPendingPermissionRequestsLocally()
            let receipt3 = ACPAgentSessionController.PromptWriteReceipt()
            let fourth = Task {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Steer 3"),
                    writeReceipt: receipt3, steeringActivePrompt: true,
                    acknowledgeBeforeTerminal: { finalAck.fulfill() }
                )
            }

            let ordered = await XCTWaiter.fulfillment(of: [finalAck, terminal], timeout: 15, enforceOrder: true)
            XCTAssertEqual(ordered, .completed)

            try await fourth.value
            for superseded in [first, second, third] {
                do {
                    try await superseded.value
                    XCTFail("Un-replied superseded prompt must settle via acknowledgedSuccessor")
                } catch ACPAgentSessionController.SupersededPromptFailure.acknowledgedSuccessor {}
            }
            XCTAssertTrue(receipt1.wasWritten)
            XCTAssertTrue(receipt2.wasWritten)
            XCTAssertTrue(receipt3.wasWritten)

            // Every superseded turn ID must be cleared so idle retirement can succeed once the turn settles.
            let retirement = await controller.claimIdleRetirement()
            XCTAssertNotNil(retirement, "Superseded turn IDs must drain cleanly after terminal completion")

            await controller.shutdown()
            let captured = await events.value.filter {
                if case let .stream(result) = $0 { return result.type != "event" }
                return true
            }
            let timerID = ACPRuntimeEventParsing.stableInvocationUUID(rawValue: "timer")
            var observed: [String] = []
            for event in captured.dropFirst() {
                switch event {
                case let .stream(result):
                    if result.type == "tool_result", result.toolInvocationID == timerID {
                        observed.append("timer completed")
                    }
                    if let text = result.text, result.type == "content" {
                        observed.append(text)
                    }
                    if result.type == "message_stop" {
                        observed.append("message_stop")
                    }
                case let .terminal(state, _):
                    XCTAssertEqual(state, .completed)
                    observed.append("terminal")
                default: break
                }
            }
            XCTAssertEqual(observed, ["ACK1", "ACK2", "ACK3", "timer completed", "DONE", "message_stop", "terminal"])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testOpenCodeTransportExitDuringAcknowledgmentLeavesControllerFailed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPResponseExit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("provider.py")
        let signal = directory.appendingPathComponent("exit")
        try #"""
        import json, sys, time
        from pathlib import Path
        for line in sys.stdin:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            result = {"sessionId": "fixture"} if method == "session/new" else {}
            if method == "session/prompt":
                result = {"stopReason": "end_turn"}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
            if method == "session/prompt":
                deadline = time.monotonic() + 15
                while not Path(__file__).with_name("exit").exists() and time.monotonic() < deadline:
                    time.sleep(0.01)
                sys.exit(3)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let provider = FixtureProvider(providerID: .openCode, script: script.path, observations: signal.path)
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let terminal = XCTestExpectation(description: "Transport failed during acknowledgment")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: XCTestExpectation(description: "First event"), terminal: terminal)
            let message = AgentMessage(systemPrompt: "", userMessage: "Reply once")
            try await controller.prompt(message, acknowledgeBeforeTerminal: {
                do { try Data().write(to: signal) } catch { XCTFail("Could not request fixture exit: \(error)") }
                let outcome = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                XCTAssertEqual(outcome, .completed)
            })
            do {
                try await controller.prompt(message)
                XCTFail("A dead provider must not admit a successor prompt")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("was failed"), error.localizedDescription)
            }
            await controller.shutdown()
            let terminalStates = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminalStates, [.failed])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func exerciseAntigravitySteering(stop: Bool, omitEarlierResponse: Bool = false, exitDuringAcknowledgment: Bool = false) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySteering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        let exitSignal = directory.appendingPathComponent("exit-after-response")
        try #"""
        #!/usr/bin/python3
        import json, sys, time
        from pathlib import Path
        exit_during_ack = \#(exitDuringAcknowledgment ? "True" : "False")
        exit_signal = Path(__file__).with_name("exit-after-response")
        stop = \#(stop ? "True" : "False")
        omit_earlier_response = \#(omitEarlierResponse ? "True" : "False")
        first = second = None
        def send(**frame):
            print(json.dumps({"jsonrpc": "2.0", **frame}), flush=True)
        def settle(request_id, reason):
            send(id=request_id, result={"stopReason": reason})
        def update(kind, **fields):
            send(method="session/update", params={"sessionId": "fixture", "update": {"sessionUpdate": kind, **fields}})
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "session/new":
                send(id=request_id, result={"sessionId": "fixture"})
            elif method == "session/prompt" and first is None:
                first = request_id
                update("tool_call", toolCallId="timer", name="schedule", title="Timer", status="in_progress")
            elif method == "session/prompt" and second is None:
                second = request_id
                if not omit_earlier_response:
                    settle(first, "end_turn")
                update("agent_message_chunk", content={"type": "text", "text": "ACK"})
                update("tool_call_update", toolCallId="timer", name="schedule", status="completed", rawOutput="TIMER")
                if not stop:
                    update("agent_message_chunk", content={"type": "text", "text": "TIMER"})
                    settle(second, "end_turn")
                    if exit_during_ack:
                        deadline = time.monotonic() + 15
                        while not exit_signal.exists() and time.monotonic() < deadline:
                            time.sleep(0.01)
                        sys.exit(3)
            elif method == "session/cancel":
                assert stop and second is not None, "steering must send prompt before any cancel"
                settle(second, "cancelled")
            elif request_id is not None:
                send(id=request_id, result={})
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let provider = AntigravityACPAgentProvider(
            executablePath: script.path, harnessPath: nil, installedRuntime: { nil }, prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ), includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Earlier prompt started streaming")
            let terminal = XCTestExpectation(description: "Owning prompt terminal")
            let acknowledgment = XCTestExpectation(description: "Owning prompt acknowledged before terminal")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent, terminal: terminal)
            let firstReturned = XCTestExpectation(description: "Earlier prompt returned")
            let first = Task {
                defer { firstReturned.fulfill() }
                try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Start timer"), acknowledgeBeforeTerminal: {
                    if omitEarlierResponse { XCTFail("A retired request must not acknowledge a missing response") }
                })
            }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start a tool")
                await controller.shutdown()
                return
            }
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            let secondReturned = XCTestExpectation(description: "Successor prompt returned")
            let second = Task {
                defer { secondReturned.fulfill() }
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Reply ACK"),
                    writeReceipt: receipt, steeringActivePrompt: true, acknowledgeBeforeTerminal: {
                        acknowledgment.fulfill()
                        if exitDuringAcknowledgment {
                            do { try Data().write(to: exitSignal) } catch { XCTFail("Could not signal fixture exit: \(error)") }
                            let failedDuringAck = await XCTWaiter.fulfillment(of: [terminal], timeout: 10)
                            XCTAssertEqual(failedDuringAck, .completed)
                        }
                    }
                )
            }
            if stop {
                guard await XCTWaiter.fulfillment(of: [firstReturned], timeout: 15) == .completed else {
                    XCTFail("The earlier prompt did not settle before Stop")
                    await controller.shutdown()
                    return
                }
                await controller.cancelPrompt()
            }
            if !exitDuringAcknowledgment {
                let acknowledgedInOrder = await XCTWaiter.fulfillment(of: [acknowledgment, terminal], timeout: 15, enforceOrder: true)
                XCTAssertEqual(acknowledgedInOrder, .completed)
            }
            let remaining = stop ? [secondReturned] : [firstReturned, secondReturned]
            guard await XCTWaiter.fulfillment(of: remaining, timeout: 15) == .completed else {
                XCTFail("The overlapping prompts did not settle")
                await controller.shutdown()
                return
            }
            try await second.value
            if omitEarlierResponse {
                do {
                    try await first.value
                    XCTFail("No response was sent for the earlier prompt")
                } catch ACPAgentSessionController.SupersededPromptFailure.acknowledgedSuccessor {}
            } else {
                try await first.value
            }
            XCTAssertTrue(receipt.wasWritten)
            let lateReceipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Too late to steer"),
                    writeReceipt: lateReceipt, steeringActivePrompt: true,
                    acknowledgeBeforeTerminal: { XCTFail("Pre-write refusal must not acknowledge input") }
                )
                XCTFail("A settled prompt cannot be steered")
            } catch {
                XCTAssertFalse(lateReceipt.mayHaveBeenWritten)
            }
            await controller.shutdown()
            // Text-less events carry quiet check-in evidence, not transcript rows.
            let captured = await events.value.filter {
                if case let .stream(result) = $0 { return result.type != "event" }
                return true
            }
            let timerID = ACPRuntimeEventParsing.stableInvocationUUID(rawValue: "timer")
            guard case let .stream(start)? = captured.first else { return XCTFail("Expected the timer start") }
            XCTAssertEqual(start.type, "tool_call")
            XCTAssertEqual(start.toolInvocationID, timerID)
            var observed: [String] = []
            for event in captured.dropFirst() {
                switch event {
                case let .stream(result):
                    if result.type == "tool_result", result.toolInvocationID == timerID {
                        observed.append("timer completed")
                    }
                    if let text = result.text, result.type == "content" {
                        observed.append(text)
                    }
                    if result.type == "message_stop" {
                        observed.append("message_stop")
                    }
                case let .terminal(state, _):
                    XCTAssertEqual(state, exitDuringAcknowledgment ? .failed : stop ? .cancelled : .completed)
                    observed.append("terminal")
                default: break
                }
            }
            XCTAssertEqual(
                observed,
                exitDuringAcknowledgment ? ["ACK", "timer completed", "TIMER", "terminal"]
                    : stop ? ["ACK", "timer completed", "message_stop", "terminal"] : ["ACK", "timer completed", "TIMER", "message_stop", "terminal"]
            )
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    #if DEBUG
        private func replayAntigravity(_ updates: [[String: Any]], mcp: Bool, interactive: Bool = false) async throws -> [AIStreamResult] {
            let names = ACPToolNameResolution(
                isRepoPromptServerIdentifier: { RepoPromptToolNameResolver.isRepoPromptServerIdentifier($0) },
                canonicalRepoPromptToolName: { RepoPromptToolNameResolver.canonicalRepoPromptToolName($0) },
                isRepoPromptToolNameWithServerPrefix: { RepoPromptToolNameResolver.isRepoPromptToolNameWithServerPrefix($0) }
            )
            let provider = AntigravityACPAgentProvider(
                executablePath: "/usr/bin/true", harnessPath: nil, installedRuntime: { nil },
                prepareSessionHome: { throw CocoaError(.fileWriteNoPermission) }, toolNames: names,
                installedCLI: { "/usr/bin/true" }, includeRepoPromptMCPServer: mcp,
                operation: interactive ? .agentMode : (mcp ? .contextBuilder : .chat)
            )
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost())
            let packets: [(String, [String: Any])] = updates.map { ("session/update", ["sessionId": "current", "update": $0]) }
            let events = await controller.test_replayQuietNotifications(packets, sessionID: "current", loadReplay: false)
            await controller.shutdown()
            let results: [AIStreamResult] = events.compactMap {
                // Quiet check-in evidence precedes each row and is covered separately.
                guard case let .stream(result) = $0, result.type != "event" else { return nil }
                return result
            }
            if results.contains(where: { $0.type == "error" }) {
                do {
                    try await controller.checkAntigravityHeadlessToolUsage()
                    XCTFail("A late tool report must invalidate the session even after shutdown")
                } catch AIProviderError.invalidConfiguration {}
            } else {
                try await controller.checkAntigravityHeadlessToolUsage()
            }
            return results
        }

        func testHeadlessAntigravityRejectsNativeCallsEvenWithoutApprovalOrVisibleResults() async throws {
            let call = ["sessionUpdate": "tool_call", "toolCallId": "one", "name": "run_command", "title": "read_file (\(ownServer))", "rawInput": "private-input"]
            let answer = ["sessionUpdate": "agent_message_chunk", "content": "untrusted output"]
            for mcp in [true, false] {
                for update in [
                    call,
                    ["sessionUpdate": "tool_call_update", "toolCallId": "unknown", "status": "in_progress"],
                    ["sessionUpdate": "usage_update", "rawOutput": "private-input", "toolCallId": "hidden"]
                ] {
                    let results = try await replayAntigravity([update, answer], mcp: mcp)
                    XCTAssertEqual(results.map(\.type), ["error"])
                    let text = try XCTUnwrap(results.first?.text)
                    XCTAssertTrue(text.contains("unexpected tool call"))
                    XCTAssertFalse(text.contains("private-input"))
                }
            }
            for mcp in [true, false] {
                let interactive = try await replayAntigravity([call, answer], mcp: mcp, interactive: true)
                XCTAssertEqual(interactive.map(\.type), ["tool_call", "content"])
            }
        }

        func testOnlyContextBuilderAcceptsQualifiedRepoPromptCallsAndTheirOwnUpdates() async throws {
            let call = ["sessionUpdate": "tool_call", "toolCallId": "one", "name": "mcp_\(ownServer)_read_file", "title": "Run mcp_\(ownServer)_read_file", "kind": "other"]
            let done = ["sessionUpdate": "tool_call_update", "toolCallId": "one", "status": "COMPLETED", "rawOutput": "result"]
            let answer = ["sessionUpdate": "agent_message_chunk", "content": "answer"]
            let allowed = try await replayAntigravity([call, done, answer], mcp: true)
            XCTAssertEqual(allowed.map(\.type), ["tool_call", "tool_result", "content"])
            XCTAssertEqual(allowed.first?.toolName, "mcp__\(ownServer)__read_file")
            let chat = try await replayAntigravity([call, done, answer], mcp: false)
            XCTAssertEqual(chat.map(\.type), ["error"])
            let replayed = try await replayAntigravity([call, done, done, answer], mcp: true)
            XCTAssertEqual(replayed.map(\.type), ["tool_call", "tool_result", "error"])
            for title in ["read_file (\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName))", "file_search (\(ownServer))", "mcp__\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)__read_file", "Run mcp_\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)_read_file"] {
                var mismatch = call
                mismatch["title"] = title
                let rejected = try await replayAntigravity([mismatch, answer], mcp: true)
                XCTAssertEqual(rejected.map(\.type), ["error"], title)
            }
            for name in ["mcp_\(ownServer)_other_read_file", "mcp__\(RepoPromptMCPServerConfiguration.grokBuildRuntimeServerName)__read_file", "read_file", "mcp_\(ownServer)_file_search", "run_command"] {
                var update = done
                update["toolName"] = name
                let rejected = try await replayAntigravity([call, update, answer], mcp: true)
                XCTAssertEqual(rejected.map(\.type), ["tool_call", "error"], name)
            }
        }
    #endif

    func testAntigravityVerifiesCompoundSelectionAndMapsTheAdvertisedEditMode() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravitySelection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-acp-fixture")
        let observations = directory.appendingPathComponent("requests.jsonl")
        try #"""
        #!/usr/bin/python3
        import json, sys
        base, level, mode = "gemini-pro", "high", "default"
        def selector(key, current, allowed):
            return {"id": key, "category": key, "type": "select", "currentValue": current,
                    "options": [{"value": value, "name": value} for value in allowed]}
        def configuration():
            return {"configOptions": [
                selector("model", base, ["gemini-pro", "gemini-flash"]),
                selector("thought_level", level, ["low", "high", "xhigh"]),
                selector("mode", mode, ["default", "accept-edits", "auto", "plan", "yolo"])]}
        for line in sys.stdin:
            request = json.loads(line)
            with open(r"\#(observations.path)", "a", encoding="utf-8") as output:
                output.write(json.dumps(request) + "\n")
            method = request.get("method")
            if "id" not in request: continue
            if method == "session/new":
                result = {"sessionId": "antigravity-fixture", **configuration(),
                          "models": {"availableModels": [
                              {"modelId": "gemini-pro-high", "name": "Pro (High)"},
                              {"modelId": "gemini-flash-low", "name": "Flash (Low)"},
                              {"modelId": "gemini-flash-xhigh", "name": "Flash (XHigh)"}]}}
            elif method == "session/set_config_option":
                params = request["params"]
                if params["configId"] == "model":
                    base, level = "gemini-flash", "low"
                elif params["configId"] == "mode":
                    assert params["value"] in ["default", "accept-edits", "yolo"]
                    mode = params["value"]
                result = configuration()
            elif method == "session/prompt":
                result = {"stopReason": "end_turn"}
            else:
                result = {}
            print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let fullAccess = OSAllocatedUnfairLock(initialState: true)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: RecordingHost(),
            diagnosticSink: { event in
                guard case let .outboundJSON(line) = event,
                      let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      frame["method"] as? String == "session/prompt"
                else { return }
                fullAccess.withLock { $0 = false }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        controller.updateAntigravityFullAccessAuthority { fullAccess.withLock { $0 } }
        do {
            _ = try await controller.bootstrap()
            let initial = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(initial?.currentModelRaw, "gemini-pro-high")
            XCTAssertEqual(initial?.options.map(\.rawValue), ["gemini-pro-high", "gemini-flash-low", "gemini-flash-xhigh"])
            try await controller.setSessionModel("gemini-flash-low")
            try await controller.applyAntigravityPermissionMode("default", yolo: false)
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false, allowPrivilegeIncrease: false)
            let defaultAfterProfileChange = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultAfterProfileChange, "A programmatic profile change cannot grant Auto Edit")
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false, isCurrent: { false })
            let defaultAfterStaleUpdate = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultAfterStaleUpdate, "A queued stale mode update cannot change the current selection")
            try await controller.applyAntigravityPermissionMode("auto_edit", yolo: false)
            let autoEditIsConfigured = await controller.hasConfiguredAntigravityPermissionMode("auto_edit", yolo: false)
            XCTAssertTrue(autoEditIsConfigured)
            try await controller.applyAntigravityPermissionMode("yolo", yolo: true)
            let yoloRequest = ACPRunRequest(
                agentKind: .antigravity, modelString: nil, workspacePath: directory.path,
                resumeSessionID: nil, attachments: [], taskLabelKind: nil,
                sessionModeID: "yolo", autoApproveAllToolPermissions: true
            )
            let canSteer = await controller.isCompatibleWith(request: yoloRequest, forActiveSteering: true)
            let canReuse = await controller.isCompatibleWith(request: yoloRequest)
            XCTAssertTrue(canSteer, "Use the granted live permission mode for the current turn")
            XCTAssertFalse(canReuse, "A fresh Yolo turn requires the appropriate launch configuration")

            // Host auto-approval can be cleared before the restrictive native mode is verified.
            await controller.setAutoApproveAllToolPermissions(false)
            let revokedReceipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(AgentMessage(userMessage: "Revoked"), writeReceipt: revokedReceipt)
                XCTFail("Revoking Full Access before the write must refuse the elevated prompt")
            } catch is CancellationError {}
            XCTAssertFalse(fullAccess.withLock { $0 }, "The fixture withdrew authority at the pipe write boundary")
            XCTAssertFalse(revokedReceipt.wasWritten)
            let beforeDowngrade = try recordedMethods(at: observations)
            XCTAssertFalse(beforeDowngrade.contains("session/prompt"))

            try await controller.applyAntigravityPermissionMode("default", yolo: false, allowPrivilegeIncrease: false)
            let defaultIsRestored = await controller.hasConfiguredAntigravityPermissionMode("default", yolo: false)
            XCTAssertTrue(defaultIsRestored, "A restrictive transition replaces a broader live mode")
            try await controller.prompt(AgentMessage(userMessage: "Safe"))
            let afterDowngrade = try recordedMethods(at: observations)
            XCTAssertEqual(afterDowngrade.filter { $0 == "session/prompt" }, ["session/prompt"])
            let selected = await controller.currentDiscoveredSessionModels()
            XCTAssertEqual(selected?.currentModelRaw, "gemini-flash-low")

            do {
                try await controller.setSessionModel("gemini-flash-xhigh")
                XCTFail("The base model alone must not confirm a reasoning-variant selection.")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("did not confirm"), error.localizedDescription)
            }
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityBootstrapKeepsRawFramesOutOfTimeoutDiagnostics() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("agy-acp-fixture")
        let warning = "W0906 123 local_connection.py:42] Retrying connection"
        let marker = "raw-websocket-fixture-payload"
        try #"""
        #!/bin/sh
        printf '%s\n' '\#(warning)' 'I0906 123 local_connection.py:42] RAW WS MSG: {"content":"\#(marker)"}' >&2
        while IFS= read -r line; do :; done
        """#.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let provider = AntigravityACPAgentProvider(
            executablePath: script.path,
            harnessPath: nil,
            installedRuntime: { nil },
            prepareSessionHome: { directory },
            toolNames: ACPToolNameResolution(
                isRepoPromptServerIdentifier: { _ in false },
                canonicalRepoPromptToolName: { _ in nil },
                isRepoPromptToolNameWithServerPrefix: { _ in false }
            ),
            includeRepoPromptMCPServer: false
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: request,
            host: RecordingHost(),
            diagnosticSink: { event in
                if case let .stderrLine(line) = event {
                    XCTAssertFalse(line.contains(marker))
                }
            },
            requestTimeouts: .init(bootstrapSeconds: 2),
            allowsProviderProcessLaunchForTesting: true
        )
        do {
            _ = try await controller.bootstrap()
            XCTFail("The fixture never responds to initialize.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(warning), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains(marker))
        }
        await controller.shutdown()
    }

    func testAntigravityUnexpectedExitSurfacesLastStderrDiagnosticWithoutTranscriptSystemEvents() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AntigravityExitStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let startupInfo = "I1121 13:38:11.713540 8556827392 main.py:80] Starting AGY ACP Server..."
        let fatalError = "E1121 13:38:11.900000 8556827392 main.py:99] OAuth token refresh failed: invalid_grant"
        let rawMarker = "raw-websocket-exit-payload"
        let unterminatedError = "fatal: missing credentials without trailing newline"

        let cases: [(name: String, scriptBody: String, exitCode: Int32, expectedStderr: String)] = [
            (
                name: "discarded-frame-after-error",
                scriptBody: #"""
                #!/bin/sh
                printf '%s\n' '\#(startupInfo)' '\#(fatalError)' 'I1121 13:38:11.901000 8556827392 local_connection.py:42] RAW WS MSG: {"content":"\#(rawMarker)"}' >&2
                exit 7
                """#,
                exitCode: 7,
                expectedStderr: fatalError
            ),
            (
                name: "unterminated-stderr-flushed-on-exit",
                scriptBody: #"""
                #!/bin/sh
                printf '%s\n' '\#(startupInfo)' >&2
                printf '%s' '\#(unterminatedError)' >&2
                exit 9
                """#,
                exitCode: 9,
                expectedStderr: unterminatedError
            )
        ]

        for testCase in cases {
            let script = directory.appendingPathComponent("agy-exit-\(testCase.name)")
            try testCase.scriptBody.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

            let provider = AntigravityACPAgentProvider(
                executablePath: script.path,
                harnessPath: nil,
                installedRuntime: { nil },
                prepareSessionHome: { directory },
                toolNames: ACPToolNameResolution(
                    isRepoPromptServerIdentifier: { _ in false },
                    canonicalRepoPromptToolName: { _ in nil },
                    isRepoPromptToolNameWithServerPrefix: { _ in false }
                ),
                includeRepoPromptMCPServer: false
            )
            let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            final class StderrRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var storage: [String] = []
                var lines: [String] {
                    lock.withLock { storage }
                }

                func append(_ line: String) {
                    lock.withLock { storage.append(line) }
                }
            }
            let recordedDiagnostics = StderrRecorder()
            let controller = try ACPAgentSessionController(
                provider: provider,
                runRequest: request,
                host: RecordingHost(),
                diagnosticSink: { event in
                    if case let .stderrLine(line) = event {
                        XCTAssertFalse(line.contains(rawMarker))
                        recordedDiagnostics.append(line)
                    }
                },
                requestTimeouts: .init(bootstrapSeconds: 5),
                allowsProviderProcessLaunchForTesting: true
            )

            let events = await controller.events
            let collected = Task { () -> [AIStreamResult] in
                var results: [AIStreamResult] = []
                for await event in events {
                    if case let .stream(result) = event {
                        results.append(result)
                    }
                }
                return results
            }

            do {
                _ = try await controller.bootstrap()
                XCTFail("Expected unexpected exit for \(testCase.name)")
            } catch {
                let description = error.localizedDescription
                XCTAssertTrue(description.contains("code \(testCase.exitCode)"), description)
                XCTAssertTrue(description.contains(testCase.expectedStderr), description)
                XCTAssertFalse(description.contains(rawMarker), description)
            }

            await controller.shutdown()
            let results = await collected.value
            XCTAssertFalse(results.contains { $0.type == "system" }, "Unexpected system events for \(testCase.name): \(results)")
            XCTAssertTrue(
                results.contains {
                    $0.type == "error"
                        && ($0.text?.contains("code \(testCase.exitCode)") == true)
                        && ($0.text?.contains(testCase.expectedStderr) == true)
                        && ($0.text?.contains(rawMarker) == false)
                },
                "Expected error event with stderr preview for \(testCase.name), got: \(results)"
            )
            XCTAssertTrue(recordedDiagnostics.lines.contains(startupInfo))
            XCTAssertTrue(recordedDiagnostics.lines.contains(testCase.expectedStderr))
        }
    }

    func testImageRefusalFollowsTheAdvertisedCapability() async throws {
        for advertised in [false, true] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPImages-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = directory.appendingPathComponent("server.py")
            try """
            import json, sys
            for line in sys.stdin:
                request = json.loads(line)
                if 'id' not in request: continue
                method = request.get('method')
                result = {}
                if method == 'initialize':
                    result = {'agentCapabilities': {'promptCapabilities': {'image': \(advertised ? "True" : "False")}}}
                elif method == 'session/new':
                    result = {'sessionId': 'fixture'}
                print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
            """.write(to: script, atomically: true, encoding: .utf8)
            let provider = FixtureProvider(
                providerID: .openCode, script: script.path, observations: directory.appendingPathComponent("observations").path
            )
            let request = ACPRunRequest(
                agentKind: .openCode, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil
            )
            let controller = try ACPAgentSessionController(
                provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true
            )
            _ = try await controller.bootstrap()
            let image = AgentFileAttachment(source: .localFile(path: "/image.png"))
            let text = AgentFileAttachment(source: .localFile(path: "/notes.txt"), kind: .text)
            let refusesImage = await controller.refusesImages(in: [text, image])
            let refusesText = await controller.refusesImages(in: [text])
            await controller.shutdown()
            XCTAssertEqual(refusesImage, !advertised)
            XCTAssertFalse(refusesText)
        }
    }

    func testRequiredHostRoutesLaunchAndReadsRegistryAtSelectionTime() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPHost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("server.py")
        let observations = directory.appendingPathComponent("observations")
        try #"""
        import json, os, sys
        with open(os.environ['OBS_FILE'], 'w') as output:
            output.write(os.environ.get('FIXTURE_ROUTE', 'missing'))
        for line in sys.stdin:
            request = json.loads(line)
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'session-one'}
            elif method == 'session/set_model':
                result = {'_meta': {'model': {'Ok': request['params']['modelId']}}}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        let clearing = expectation(description: "original shutdown entered host cleanup")
        let joined = expectation(description: "second shutdown joined original producer")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let host = RecordingHost(beforeClear: {
            clearing.fulfill()
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        })
        host.setSnapshot("old")
        let provider = FixtureProvider(providerID: .grokBuild, script: script.path, observations: observations.path)
        let request = ACPRunRequest(agentKind: .grokBuild, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(
            provider: provider, runRequest: request, host: host,
            diagnosticSink: { event in
                if case .info("Joining ACP controller shutdown") = event { joined.fulfill() }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        XCTAssertEqual(host.events(), ["configuration", "preflight-init"])
        do {
            _ = try await controller.bootstrap()
            XCTAssertEqual(try String(contentsOf: observations, encoding: .utf8), "carrier")
            XCTAssertEqual(Array(host.events().prefix(6)), ["configuration", "preflight-init", "filter", "carrier", "preflight-launch", "register"])
            do {
                try await controller.setSessionModel("new")
                XCTFail("A model absent from the current registry must be rejected")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("not in the discovered model set"))
            }
            host.setSnapshot("new")
            try await controller.setSessionModel("new")
            XCTAssertGreaterThanOrEqual(host.events().count(where: { $0 == "registry" }), 2)
            let original = Task { await controller.shutdown() }
            await fulfillment(of: [clearing], timeout: 10)
            let repeated = Task { await controller.shutdown() }
            repeated.cancel()
            await fulfillment(of: [joined], timeout: 10)
            XCTAssertFalse(host.events().contains("clear"), "The original host cleanup is still suspended")
            release.continuation.yield(())
            await repeated.value
            XCTAssertTrue(host.events().contains("clear"), "A cancelled waiter must still join actual shutdown completion")
            await original.value
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        } catch {
            release.continuation.finish()
            await controller.shutdown()
            throw error
        }
    }

    /// #1699: Devin's retryable `EmptyResponse` fails only the turn. The live process and session
    /// stay open, nothing is cancelled or resent, and the next explicit prompt runs in that session.
    /// A steer already waiting on the turn when the error lands is refused, as after any failed turn.
    func testDevinEmptyResponseFailsTheTurnButKeepsTheSessionForTheNextPrompt() async throws {
        for (retryable, steers) in [(true, false), (false, false), (true, true)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPEmptyResponse-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let script = directory.appendingPathComponent("server.py")
            let observations = directory.appendingPathComponent("requests.jsonl")
            try #"""
            import json, os, sys
            prompts = 0
            held = None
            for line in sys.stdin:
                request = json.loads(line)
                with open(os.environ['OBS_FILE'], 'a') as output:
                    output.write(json.dumps(request) + '\n')
                if request.get('method') == 'session/cancel' and held is not None:
                    error = json.loads(os.environ['FIXTURE_PROMPT_ERROR'])
                    print(json.dumps({'jsonrpc': '2.0', 'id': held, 'error': error}), flush=True)
                    held = None
                    continue
                if 'id' not in request: continue
                method = request.get('method')
                reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {}}
                if method == 'initialize':
                    reply['result'] = {'agentCapabilities': {}}
                elif method == 'session/new':
                    reply['result'] = {'sessionId': 'devin-session'}
                elif method == 'session/prompt':
                    prompts += 1
                    if prompts == 1 and \#(steers ? "True" : "False"):
                        held = request['id']
                        continue
                    if prompts == 1:
                        del reply['result']
                        reply['error'] = json.loads(os.environ['FIXTURE_PROMPT_ERROR'])
                    else:
                        reply['result'] = {'stopReason': 'end_turn'}
                print(json.dumps(reply), flush=True)
            """#.write(to: script, atomically: true, encoding: .utf8)
            let promptError: [String: Any] = [
                "code": -32021,
                "message": "The model ended its turn without a response. Send a message to continue.",
                "data": ["cognition.ai/errorKind": "empty_response", "cognition.ai/retryable": retryable]
            ]
            var provider = FixtureProvider(providerID: .grokBuild, script: script.path, observations: observations.path)
            provider.promptError = try String(decoding: JSONSerialization.data(withJSONObject: promptError), as: UTF8.self)
            provider.promptErrorClassifier = makeDevinProvider()
            let host = RecordingHost(allowsDiagnostics: true)
            let request = ACPRunRequest(agentKind: .grokBuild, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
            let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: host, allowsProviderProcessLaunchForTesting: true)
            addTeardownBlock { await controller.shutdown() }
            _ = try await controller.bootstrap()
            let message = AgentMessage(systemPrompt: "", userMessage: "Run the tools", resumeSessionID: nil)

            let firstEvents = await controller.events
            let firstPrompt = Task { try await controller.prompt(message) }
            if steers {
                var sent = false
                for _ in 0 ..< 100 where !sent {
                    sent = try recordedMethods(at: observations).contains("session/prompt")
                    if !sent { try await Task.sleep(nanoseconds: 20_000_000) }
                }
                do {
                    try await controller.interruptActivePromptForSteering()
                    XCTFail("A steer waiting on the turn when the provider ends it must be refused")
                } catch {}
            }
            do {
                try await firstPrompt.value
                XCTFail("The provider error must fail the turn")
            } catch {
                XCTAssertEqual(error is ACPSessionPreservingPromptFailure, retryable, "\(error)")
            }
            let firstTerminal = await terminalEvent(in: firstEvents)
            XCTAssertEqual(firstTerminal?.state, .failed)
            let reusable = await controller.hasReusableSession
            let retained = await controller.retainsSessionAfterLastPromptFailure
            XCTAssertEqual(reusable, retryable)
            XCTAssertEqual(retained, retryable)
            let methods = try recordedMethods(at: observations)
            XCTAssertEqual(methods.count(where: { $0 == "session/prompt" }), 1, "The failed turn must never be resent")

            guard retryable else {
                XCTAssertTrue(try XCTUnwrap(firstTerminal?.errorText).contains("cognition.ai"), "Unclassified errors keep today's detail")
                let retired = await controller.isRetired
                XCTAssertTrue(retired)
                var cancelled = false
                for _ in 0 ..< 100 where !cancelled {
                    cancelled = try recordedMethods(at: observations).contains("session/cancel")
                    if !cancelled { try await Task.sleep(nanoseconds: 50_000_000) }
                }
                XCTAssertTrue(cancelled, "An ordinary prompt failure still cancels the provider turn")
                continue
            }
            XCTAssertEqual(firstTerminal?.errorText, DevinACPAgentProvider.emptyResponseUserMessage)
            do {
                try await controller.interruptActivePromptForSteering()
                XCTFail("Steering into the failed turn's run must be refused, as after any failed turn")
            } catch {}
            let prepared = await controller.prepareForNextTurn()
            XCTAssertTrue(prepared)
            let secondEvents = await controller.events
            try await controller.prompt(message)
            let secondTerminal = await terminalEvent(in: secondEvents)
            XCTAssertEqual(secondTerminal?.state, .completed)
            let retainedAfterSuccess = await controller.retainsSessionAfterLastPromptFailure
            XCTAssertFalse(retainedAfterSuccess)
            let allMethods = try recordedMethods(at: observations)
            XCTAssertEqual(allMethods.count(where: { $0 == "initialize" }), 1, "The next prompt must reuse the live process")
            XCTAssertEqual(allMethods.count(where: { $0 == "session/new" }), 1)
            XCTAssertEqual(allMethods.count(where: { $0 == "session/prompt" }), 2)
            XCTAssertFalse(allMethods.contains("session/load"))
            XCTAssertEqual(allMethods.count(where: { $0 == "session/cancel" }), steers ? 1 : 0, "Only the steer cancels")
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
        }
    }

    func testDevinStderrStaysOutOfTheTranscriptButReachesDiagnostics() async throws {
        let warning = "2026-10-01T16:04:15.144229Z  WARN run_acp_server: [MCP] environment variable 'MISSING' is not set"
        let directory = try makeStderrFixtureDirectory()
        let diagnostics = StderrDiagnosticRecorder()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: ["print(\(Self.pythonLiteral(warning)), file=sys.stderr, flush=True)"],
            diagnostics: diagnostics
        )
        let collected = await collectStreamResults(from: controller)

        _ = try await controller.bootstrap()
        try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "hi", resumeSessionID: nil), request: makeDevinStderrRequest(directory))
        for _ in 0 ..< 500 where !diagnostics.lines.contains(warning) {
            try await Task.sleep(for: .milliseconds(10))
        }
        await controller.shutdown()
        let results = await collected.value

        XCTAssertEqual(diagnostics.lines, [warning])
        XCTAssertFalse(results.contains { $0.type == "system" }, "Process stderr must never become transcript content")
        XCTAssertFalse(results.compactMap(\.text).joined().contains(warning))
    }

    func testProcessExitAndShutdownReleaseAllThreePipesWhileHandlesAreRetained() async throws {
        for unexpectedExit in [true, false] {
            let directory = try makeStderrFixtureDirectory()
            let controller = try makeDevinStderrController(directory: directory, sessionNew: [
                "reply['result'] = {'sessionId': 'fixture'}",
                "print(json.dumps(reply), flush=True)",
                "sys.stdin.readline()",
                "os._exit(7)"
            ])
            _ = try await controller.bootstrap()
            let installed = await controller.process
            let process = try XCTUnwrap(installed)
            let descriptors = try [XCTUnwrap(process.stdin), process.stdout, process.stderr].map { handle in
                var info = Darwin.stat()
                XCTAssertEqual(fstat(handle.fileDescriptor, &info), 0)
                return (fd: handle.fileDescriptor, inode: info.st_ino)
            }
            if unexpectedExit {
                let events = await controller.events
                let finished = expectation(description: "unexpected exit retired the transport")
                let collect = Task {
                    for await _ in events {}
                    finished.fulfill()
                }
                defer { collect.cancel() }
                try await controller.sendJSONLine(["method": "fixture/exit"])
                await fulfillment(of: [finished], timeout: 5)
            } else {
                await controller.shutdown()
            }
            func remaining() -> Int {
                // The numeric fd can already have been reused by another test.
                descriptors.count(where: { endpoint in
                    var info = Darwin.stat()
                    return fstat(endpoint.fd, &info) == 0 && info.st_ino == endpoint.inode
                })
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while remaining() > 0, ContinuousClock.now < deadline {
                await Task.yield()
            }
            withExtendedLifetime(process) { XCTAssertEqual(remaining(), 0, "unexpectedExit=\(unexpectedExit)") }
            let current = await controller.process
            XCTAssertNil(current)
            await controller.shutdown()
        }
    }

    func testDevinProcessFailureKeepsTheFinalUnterminatedStderrLine() async throws {
        let directory = try makeStderrFixtureDirectory()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: ["sys.stderr.write('permission denied while reading test config')", "sys.stderr.flush()", "os._exit(7)"]
        )
        let collected = await collectStreamResults(from: controller)

        do {
            _ = try await controller.bootstrap()
            XCTFail("session/new never completes; the process exited")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("permission denied while reading test config"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("code 7"), error.localizedDescription)
        }
        await controller.shutdown()
        let results = await collected.value
        XCTAssertFalse(results.contains { $0.type == "system" })
    }

    func testDevinProcessFailureDoesNotWaitForADescendantHoldingStderrOpen() async throws {
        let directory = try makeStderrFixtureDirectory()
        let controller = try makeDevinStderrController(
            directory: directory,
            sessionNew: [
                "if os.fork() == 0:",
                "    time.sleep(8)",
                "    os._exit(0)",
                "os.write(sys.stderr.fileno(), b'permission denied while reading test config')",
                "os._exit(7)"
            ]
        )
        let collected = await collectStreamResults(from: controller)
        let started = ContinuousClock.now

        do {
            _ = try await controller.bootstrap()
            XCTFail("session/new never completes; the process exited")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("permission denied while reading test config"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("code 7"), error.localizedDescription)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(6), "Failure must not wait for the descendant's stderr EOF")
        await controller.shutdown()
        _ = await collected.value
    }

    private func makeStderrFixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPDevinStderr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeDevinStderrRequest(_ directory: URL) -> ACPRunRequest {
        ACPRunRequest(agentKind: .devin, modelString: nil, workspacePath: directory.path, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
    }

    private func makeDevinStderrController(
        directory: URL,
        sessionNew: [String],
        diagnostics: StderrDiagnosticRecorder? = nil
    ) throws -> ACPAgentSessionController {
        let script = directory.appendingPathComponent("server.py")
        let body = sessionNew.map { "        \($0)" }.joined(separator: "\n")
        try """
        import json, os, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            if 'id' not in request: continue
            method = request.get('method')
            reply = {'jsonrpc': '2.0', 'id': request['id'], 'result': {}}
            if method == 'initialize':
                reply['result'] = {'agentCapabilities': {}}
            elif method == 'session/new':
        \(body)
                reply['result'] = {'sessionId': 'devin-session'}
            elif method == 'session/prompt':
                reply['result'] = {'stopReason': 'end_turn'}
            print(json.dumps(reply), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        var provider = FixtureProvider(
            providerID: .devin,
            script: script.path,
            observations: directory.appendingPathComponent("requests.jsonl").path
        )
        provider.stderrDisposition = .diagnosticsOnly
        let controller = try ACPAgentSessionController(
            provider: provider,
            runRequest: makeDevinStderrRequest(directory),
            host: RecordingHost(allowsDiagnostics: true),
            diagnosticSink: { event in
                if case let .stderrLine(line) = event { diagnostics?.append(line) }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        addTeardownBlock { await controller.shutdown() }
        return controller
    }

    private func collectStreamResults(from controller: ACPAgentSessionController) async -> Task<[AIStreamResult], Never> {
        let events = await controller.events
        return Task {
            var results: [AIStreamResult] = []
            for await event in events {
                if case let .stream(result) = event { results.append(result) }
            }
            return results
        }
    }

    private static func pythonLiteral(_ text: String) -> String {
        String(decoding: (try? JSONEncoder().encode(text)) ?? Data("\"\"".utf8), as: UTF8.self)
    }

    private func terminalEvent(in events: AsyncStream<NormalizedAgentRuntimeEvent>) async -> (state: AgentSessionRunState, errorText: String?)? {
        for await event in events {
            if case let .terminal(state, errorText) = event { return (state, errorText) }
        }
        return nil
    }

    private func makeDevinProvider() -> DevinACPAgentProvider {
        DevinACPAgentProvider(
            config: DevinAgentConfig(additionalPathHints: []),
            repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration(name: "fixture-host", command: "/usr/bin/true"),
            launchResolver: DevinACPLaunchResolver(
                launchEnvironmentProvider: { _ in ACPLaunchEnvironment(environment: [:]) },
                supplementalPathProvider: { $0 },
                environmentFilter: { value, _ in value }
            ),
            isolateForeignMCPImports: false,
            toolNames: ACPToolNameResolution(isRepoPromptServerIdentifier: { _ in false }, canonicalRepoPromptToolName: { _ in nil }, isRepoPromptToolNameWithServerPrefix: { _ in false }),
            permissionArguments: { _ in [] },
            prepareIntegration: { _, _, _, _ in throw CancellationError() },
            cleanupIntegration: { _ in }
        )
    }
}

private func recordedMethods(at url: URL) throws -> [String] {
    try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
        let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        return request?["method"] as? String
    }
}

private struct FixtureProvider: ACPAgentProvider, ACPDirectSessionModelProvider {
    let providerID: ACPProviderID
    let script: String
    let observations: String
    var emitsFixtureText = false
    var responseText: String?
    var promptError: String?
    /// Classifies prompt errors with Devin's shipped rules.
    var promptErrorClassifier: DevinACPAgentProvider?
    /// Overrides the default stderr classification, as Devin does.
    var stderrDisposition: ACPStderrLineDisposition?

    func support(for _: ACPRunRequest) async throws -> ACPSupportResult {
        .supported
    }

    func makeLaunchConfiguration(for _: ACPRunRequest) throws -> ACPLaunchConfiguration {
        var environment = ["OBS_FILE": observations]
        if let responseText {
            environment["FIXTURE_RESPONSE"] = responseText
        }
        if let promptError {
            environment["FIXTURE_PROMPT_ERROR"] = promptError
        }
        return ACPLaunchConfiguration(providerID: providerID, command: "/usr/bin/python3", arguments: ["-u", script], environment: environment, workingDirectory: nil, additionalPathHints: [], enableDebugLogging: false)
    }

    func makeSessionConfiguration(for request: ACPRunRequest, mcpServer: RepoPromptMCPServerConfiguration) throws -> ACPSessionConfiguration {
        XCTAssertEqual(mcpServer.name, "fixture-host")
        let workingDirectory = request.workspacePath ?? FileManager.default.temporaryDirectory.path
        let mode: ACPSessionConfiguration.Mode = if let resume = request.resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !resume.isEmpty {
            .load(existingSessionID: resume)
        } else {
            .new
        }
        return ACPSessionConfiguration(mode: mode, workingDirectory: workingDirectory, mcpServers: [])
    }

    func buildPromptBlocks(for message: AgentMessage, request _: ACPRunRequest) throws -> [[String: Any]] {
        message.userMessage.isEmpty ? [] : [["type": "text", "text": message.userMessage]]
    }

    func normalizeSessionUpdate(_ update: [String: Any], sessionID _: String) -> [NormalizedAgentRuntimeEvent] {
        guard emitsFixtureText, let text = update["fixtureText"] as? String else { return [] }
        return [.stream(AIStreamResult(type: "content", text: text))]
    }

    func normalizeError(_ error: Error) -> Error {
        error
    }

    func stderrLineDisposition(_ line: String) -> ACPStderrLineDisposition {
        stderrDisposition ?? (shouldEmitStderrLine(line) ? .transcript : .diagnosticsOnly)
    }

    func sessionPreservingPromptFailure(forResponseError error: [String: Any]) -> ACPSessionPreservingPromptFailure? {
        promptErrorClassifier?.sessionPreservingPromptFailure(forResponseError: error)
    }

    func parseDirectSessionModelSnapshot(from _: [String: Any]) -> ACPProviderModelSnapshotResult {
        .absent
    }

    func parseDirectSessionEffortReport(from _: [[String: Any]], sessionID _: String, options _: [AgentModelOption]) -> ACPDirectSessionEffortReport? {
        nil
    }

    func makeDirectModelSelectionRequest(sessionID: String, baseModelRaw: String, reasoningEffortRaw _: String?) -> ACPDirectModelSelectionRequest {
        ACPDirectModelSelectionRequest(method: "session/set_model", params: ["sessionId": sessionID, "modelId": baseModelRaw], expectedConfirmationModelRaw: baseModelRaw)
    }
}

private final class RecordingHost: ACPAgentSessionHost, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    private var snapshot: ACPDiscoveredSessionModels?
    private var initialConfiguration: ACPSessionConfiguration?
    private let clearedExpectation: XCTestExpectation?
    private let allowsDiagnostics: Bool
    private let expectsManualPermission: Bool
    private let beforeClear: (@Sendable () async -> Void)?

    private let beforeFilter: (@Sendable () async -> Void)?

    init(
        clearedExpectation: XCTestExpectation? = nil,
        allowsDiagnostics: Bool = false,
        expectsManualPermission: Bool = false,
        beforeClear: (@Sendable () async -> Void)? = nil,
        beforeFilter: (@Sendable () async -> Void)? = nil
    ) {
        self.beforeFilter = beforeFilter
        self.clearedExpectation = clearedExpectation
        self.allowsDiagnostics = allowsDiagnostics
        self.expectsManualPermission = expectsManualPermission
        self.beforeClear = beforeClear
    }

    private func record(_ event: String) {
        lock.withLock { recorded.append(event) }
    }

    func events() -> [String] {
        lock.withLock { recorded }
    }

    func initialSessionConfiguration() -> ACPSessionConfiguration? {
        lock.withLock { initialConfiguration }
    }

    func setSnapshot(_ raw: String) {
        let option = AgentModelOption(rawValue: raw, displayName: raw, description: nil, isPlaceholderDefault: false, isProviderDefault: false)
        lock.withLock { snapshot = ACPDiscoveredSessionModels(options: [option], currentModelRaw: nil) }
    }

    var applicationVersion: String {
        "fixture"
    }

    var repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration {
        record("configuration")
        return RepoPromptMCPServerConfiguration(name: "fixture-host", command: "/usr/bin/true")
    }

    var cursorAutoModelRaw: String {
        "auto"
    }

    func preflightInjectedMCPServers(in configuration: ACPSessionConfiguration) throws {
        lock.withLock {
            initialConfiguration = configuration
            recorded.append("preflight-init")
        }
    }

    func preflightInjectedMCPServers(in _: ACPSessionConfiguration, environment: [String: String]) throws {
        XCTAssertEqual(environment["FIXTURE_ROUTE"], "carrier")
        record("preflight-launch")
    }

    func mcpClientNameHint(for _: AgentProviderKind) -> String? {
        "fixture-client"
    }

    func displayName(for _: AgentProviderKind) -> String {
        "Fixture"
    }

    func normalizedModelParameterSelections(_ selections: [ACPModelParameterSelection]) -> [ACPModelParameterSelection] {
        selections
    }

    func canonicalParameterModelRaw(_ raw: String, providerID _: ACPProviderID) -> String {
        raw
    }

    func parameterIdentityMatches(_: ACPModelParameterSelection, providerID _: ACPProviderID, baseModelRaw _: String, kind _: ACPModelParameterKind) -> Bool {
        XCTFail("Unexpected identity lookup")
        return false
    }

    func recognizedDevinPermissionMode(_: String?) -> Bool {
        XCTFail("Unexpected Devin policy")
        return false
    }

    func normalizedDevinPermissionMode(_ mode: String?) -> String? {
        mode
    }

    func devinThinkingSelection(for _: String) -> ACPDevinThinkingSelection? {
        XCTFail("Unexpected Devin lookup")
        return nil
    }

    func grokDecomposition(raw: String, options: [AgentModelOption]) -> ACPGrokModelDecomposition? {
        options.first(where: { $0.rawValue == raw }).map { ACPGrokModelDecomposition(base: $0, explicitEffort: nil) }
    }

    func grokCompoundRaw(base: String, effort _: CodexReasoningEffort?) -> String {
        base
    }

    func resolvedModelSnapshot(for _: ACPProviderID) -> ACPDiscoveredSessionModels? {
        record("registry")
        return lock.withLock { snapshot }
    }

    func publishDiscoveredModels(_: ACPDiscoveredSessionModels, for _: ACPProviderID) {
        record("publish")
    }

    func filterEnvironment(_ environment: [String: String], launchConfiguration _: ACPLaunchConfiguration, kind _: AgentProviderKind) async -> [String: String] {
        record("filter")
        await beforeFilter?()
        var result = environment
        result["FIXTURE_ROUTE"] = "filtered"
        return result
    }

    func mergingCurrentCarrier(into environment: [String: String]) -> [String: String] {
        record("carrier")
        var result = environment
        result["FIXTURE_ROUTE"] = "carrier"
        return result
    }

    func registerExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        record("register")
    }

    func clearExpectedAgentPID(_: pid_t, clientName: String, runID _: UUID?) async {
        XCTAssertEqual(clientName, "fixture-client")
        await beforeClear?()
        record("clear")
        clearedExpectation?.fulfill()
    }

    func permissionIsAutoSelectable(optionID _: String?, providerID _: ACPProviderID) -> Bool {
        XCTFail("Unexpected permission policy")
        return false
    }

    func permissionOneTimeAllow(options: [(optionID: String, kind: String)], providerID: ACPProviderID) -> String? {
        if expectsManualPermission, providerID == .antigravity, options.isEmpty { return nil }
        XCTFail("Unexpected permission policy")
        return nil
    }

    func permissionOneTimeReject(options _: [(optionID: String, kind: String)]) -> String? {
        XCTFail("Unexpected permission policy")
        return nil
    }

    #if DEBUG
        func diagnosticErrorKind(_: Error) -> String {
            "fixture"
        }

        func recordRunRoutingEvent(runID _: UUID, event: String, fields _: [String: String]) async {
            if allowsDiagnostics {
                record("routing:\(event)")
            } else {
                XCTFail("Unexpected diagnostics")
            }
        }
    #endif
}

final class ACPCLIProviderExecutionTests: XCTestCase {
    func testInjectedConfigurationIsResolvedPerRequestAndTerminalStreamsReleaseEachProcess() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: false)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) terminal processes released")
            cleared.expectedFulfillmentCount = 2
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            final class ModelBox: @unchecked Sendable {
                private let lock = NSLock()
                private var values: [AIModel] = []

                func append(_ model: AIModel) {
                    lock.withLock { values.append(model) }
                }

                var snapshot: [AIModel] {
                    lock.withLock { values }
                }
            }
            let configuredModels = ModelBox()
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { model in
                configuredModels.append(model)
                return model == consumer.model("second") ? "second" : "first"
            }
            XCTAssertTrue(configuredModels.snapshot.isEmpty, "Construction must not eagerly snapshot request policy")
            for name in ["first", "second"] {
                let result = try await cli.completeMessage(AIMessage(systemPrompt: "", userMessage: "Execute"), model: consumer.model(name), maxTokens: nil)
                XCTAssertEqual(result.text, name, "Injected config must reach the actual provider process for this request")
            }
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(configuredModels.snapshot, [consumer.model("first"), consumer.model("second")])
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 2)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 2)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertEqual(methods.count(where: { $0 == "session/new" }), 2)
            XCTAssertEqual(methods.count(where: { $0 == "session/prompt" }), 2)
            XCTAssertFalse(methods.contains("session/load"), "CLI requests must not resume an earlier conversation")
        }
    }

    func testCancellingCLIConsumptionDisposesTheExistingHeadlessController() async throws {
        for consumer in Consumer.allCases {
            let fixture = try makeFixture(consumer: consumer, holdPrompt: true)
            defer { try? FileManager.default.removeItem(at: fixture.directory) }
            let cleared = expectation(description: "\(consumer) cancelled process released")
            let content = expectation(description: "\(consumer) partial content received")
            let host = RecordingHost(clearedExpectation: cleared, allowsDiagnostics: true)
            let cli = makeCLI(consumer: consumer, fixture: fixture.provider, host: host) { _ in "partial" }
            let stream = try await cli.streamMessage(AIMessage(systemPrompt: "", userMessage: "Wait for cancellation"), model: consumer.model("partial"), maxTokens: nil)
            let execution = Task {
                do {
                    for try await result in stream {
                        if result.type == "content", result.text == "partial" {
                            content.fulfill()
                        }
                    }
                } catch {
                    if !Task.isCancelled {
                        XCTFail("Unexpected stream failure: \(error)")
                    }
                }
            }
            await fulfillment(of: [content], timeout: 10)
            execution.cancel()
            _ = await execution.result
            await fulfillment(of: [cleared], timeout: 10)
            await cli.dispose()
            await cli.dispose()
            XCTAssertEqual(host.events().count(where: { $0 == "register" }), 1)
            XCTAssertEqual(host.events().count(where: { $0 == "clear" }), 1)
        }
    }

    func testOpenCodeStaleTerminationCannotRemoveTheReplacementProvider() {
        final class Provider {}
        let first = Provider()
        let second = Provider()
        let third = Provider()
        let store = ActiveOpenCodeCLIProviderStore<Provider>()
        XCTAssertNil(store.replace(first))
        XCTAssertTrue(store.replace(second) === first)
        XCTAssertTrue(store.remove(first))
        XCTAssertTrue(store.contains(second))
        XCTAssertTrue(store.replace(third) === second)
        XCTAssertTrue(store.remove(second))
        XCTAssertTrue(store.contains(third))
        let remaining = store.removeAll()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertTrue(remaining.first === third)
        XCTAssertFalse(store.contains(third))
        XCTAssertNil(store.replace(first), "Draining must retire the current-provider identity too")
    }

    private enum Consumer: CaseIterable {
        case cursor
        case openCode

        var providerID: ACPProviderID {
            switch self {
            case .cursor: .cursor
            case .openCode: .openCode
            }
        }

        var sessionMode: String {
            switch self {
            case .cursor: CursorAgentConfig.promptOnlySessionModeID
            case .openCode: OpenCodeAgentConfig.managedNoToolsSessionModeID
            }
        }

        func model(_ name: String) -> AIModel {
            switch self {
            case .cursor: .cursorCustom(name: name)
            case .openCode: .openCodeCustom(name: name)
            }
        }
    }

    private func makeCLI(
        consumer: Consumer,
        fixture: FixtureProvider,
        host: RecordingHost,
        resolveConfiguration: @escaping @Sendable (AIModel) -> String
    ) -> any AIProvider {
        switch consumer {
        case .cursor:
            CursorCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return CursorAgentConfig(enableDebugLogging: name == "second", modelString: name, includeRepoPromptMCPServer: false, sessionModeID: CursorAgentConfig.promptOnlySessionModeID)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return CursorACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath, baseModel: nil,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        applySelectedModel: { _, _ in }
                    )
                }
            )
        case .openCode:
            OpenCodeCLIProvider(
                configurationFactory: { model in
                    let name = resolveConfiguration(model)
                    return OpenCodeAgentConfig(modelString: name, enableDebugLogging: name == "second", includeRepoPromptMCPServer: false, toolProfile: .noTools)
                },
                headlessProviderFactory: { config, workspacePath in
                    XCTAssertNil(workspacePath)
                    var configured = fixture
                    configured.responseText = config.modelString
                    let provider = configured
                    return OpenCodeACPHeadlessAgentProvider(
                        config: config, workspacePath: workspacePath,
                        providerFactory: { _ in provider },
                        controllerFactory: { provider, request, diagnosticSink in
                            try ACPAgentSessionController(provider: provider, runRequest: request, host: host, diagnosticSink: diagnosticSink, allowsProviderProcessLaunchForTesting: true)
                        },
                        selectedModel: { _ in nil }
                    )
                }
            )
        }
    }

    func testOpenCodeSteeringStillCancelsTheActivePromptBeforeWritingItsSuccessor() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let message = AgentMessage(systemPrompt: "", userMessage: "First")
            let first = Task { try await controller.prompt(message) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            XCTAssertFalse(controller.steersWithoutCancellingPrompt)
            try await controller.interruptActivePromptForSteering()
            try await first.value
            try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "Second"))
            let methods = try recordedMethods(at: fixture.observations).filter { $0 == "session/prompt" || $0 == "session/cancel" }
            XCTAssertEqual(methods, ["session/prompt", "session/cancel", "session/prompt"])
            await controller.shutdown()
            guard case .stream? = await events.value.first else { return XCTFail("Expected the original prompt's update") }
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstAbandonSteeringReplacementPublishesHeldTerminalOnce() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let batchID = UUID()
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: batchID)
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }
            XCTAssertEqual(token.replacementBatchID, batchID)

            // Abandoning the token before replacement write must publish the held .cancelled terminal once.
            await controller.abandonSteeringReplacement(token: token)
            await controller.abandonSteeringReplacement(token: token) // idempotent
            await controller.shutdown()

            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testCancelFirstPrewriteFailureOverridesHeldTerminalWithSingleFailure() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "OpenCode started"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "Original OpenCode prompt started streaming")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                await controller.shutdown()
                return
            }
            let disposition = try await controller.interruptActivePromptForSteering(replacementBatchID: UUID())
            try await first.value
            guard case let .interrupted(token) = disposition else {
                XCTFail("Expected .interrupted(token), got \(disposition)")
                await controller.shutdown()
                return
            }

            // A non-emitting prewrite refusal (budget exceeded) must release the held .cancelled terminal.
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "oversized replacement"),
                    maximumTextBytes: 4,
                    replacementToken: token
                )
                XCTFail("Expected PromptTextBudgetExceeded")
            } catch is ACPAgentSessionController.PromptTextBudgetExceeded {}

            await controller.shutdown()
            let terminals = await events.value.compactMap { event -> AgentSessionRunState? in
                if case let .terminal(state, _) = event { return state }
                return nil
            }
            XCTAssertEqual(terminals, [.cancelled])
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testInitialPromptCancelledDuringEncodingRemainsRevocable() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let controller = try ACPAgentSessionController(
            provider: fixture.provider, runRequest: request, host: RecordingHost(),
            diagnosticSink: { event in
                guard case let .outboundJSON(line) = event,
                      let frame = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      frame["method"] as? String == "session/prompt"
                else { return }
                cancelled.withLock { $0 = true }
                withUnsafeCurrentTask { $0?.cancel() }
            },
            allowsProviderProcessLaunchForTesting: true
        )
        do {
            _ = try await controller.bootstrap()
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            let producer = Task {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "cancel before write"), writeReceipt: receipt
                )
            }
            if case .success = await producer.result { XCTFail("Cancelled prompt completed") }
            XCTAssertTrue(cancelled.withLock { $0 })
            XCTAssertTrue(receipt.tryRevokeBeforeWrite())
            XCTAssertFalse(receipt.mayHaveBeenWritten)
            XCTAssertFalse(try recordedMethods(at: fixture.observations).contains("session/prompt"))
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testRevokedPromptWriteReceiptFailsClosedBeforeSendingWireBytes() async throws {
        let fixture = try makeFixture(consumer: .openCode, holdPrompt: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let request = ACPRunRequest(agentKind: .openCode, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        var provider = fixture.provider
        provider.responseText = "Should not run"
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            XCTAssertTrue(receipt.tryRevokeBeforeWrite())
            XCTAssertTrue(receipt.isRevokedBeforeWrite)

            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Revoked before wire"),
                    writeReceipt: receipt
                )
                XCTFail("Expected controller.prompt to refuse revoked receipt before write")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten)
            XCTAssertFalse(receipt.wasWritten)
            let methods = try recordedMethods(at: fixture.observations)
            XCTAssertFalse(methods.contains("session/prompt"), "Revoked receipt must never write session/prompt to wire")
            await controller.shutdown()
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    func testAntigravityOverlapZeroByteBrokenPipeRemainsDefinitivelyUnwritten() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let observations = directory.appendingPathComponent("antigravity-epipe.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys, time
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': 'default', 'options': [{'value': 'default', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                # Close stdin FD before emitting chunk so any overlap write hits immediate zero-byte EPIPE
                # while the first prompt remains active and the process stays alive.
                os.close(0)
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': 'Antigravity started'}}}), flush=True)
                time.sleep(30)
                break
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)

        let provider = FixtureProvider(
            providerID: .antigravity,
            script: script.path,
            observations: observations.path,
            emitsFixtureText: true,
            responseText: "Antigravity started"
        )
        let request = ACPRunRequest(agentKind: .antigravity, modelString: nil, workspacePath: nil, resumeSessionID: nil, attachments: [], taskLabelKind: nil)
        let controller = try ACPAgentSessionController(provider: provider, runRequest: request, host: RecordingHost(), allowsProviderProcessLaunchForTesting: true)
        do {
            _ = try await controller.bootstrap()
            let firstEvent = XCTestExpectation(description: "First Antigravity prompt started and closed stdin")
            let events = await collectACPEvents(controller.currentEventsStream(), firstEvent: firstEvent)
            let first = Task { try await controller.prompt(AgentMessage(systemPrompt: "", userMessage: "First")) }
            guard await XCTWaiter.fulfillment(of: [firstEvent], timeout: 15) == .completed else {
                XCTFail("Fixture did not start the first prompt")
                first.cancel()
                await controller.shutdown()
                return
            }

            let receipt = ACPAgentSessionController.PromptWriteReceipt()
            do {
                try await controller.prompt(
                    AgentMessage(systemPrompt: "", userMessage: "Overlap zero-byte EPIPE"),
                    writeReceipt: receipt,
                    steeringActivePrompt: true
                )
                XCTFail("Expected overlap prompt to throw on closed stdin pipe")
            } catch {}

            XCTAssertFalse(receipt.mayHaveBeenWritten, "Zero-byte EPIPE on Antigravity overlap must remain definitively unwritten")
            XCTAssertFalse(receipt.wasWritten)
            first.cancel()
            await controller.shutdown()
            _ = await events.value
        } catch {
            await controller.shutdown()
            throw error
        }
    }

    private func makeFixture(consumer: Consumer, holdPrompt: Bool) throws -> (directory: URL, observations: URL, provider: FixtureProvider) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ACPCLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let observations = directory.appendingPathComponent(holdPrompt ? "hold.jsonl" : "terminal.jsonl")
        let script = directory.appendingPathComponent("server.py")
        try #"""
        import json, os, sys
        first_prompt = True
        held_prompt = None
        for line in sys.stdin:
            request = json.loads(line)
            with open(os.environ['OBS_FILE'], 'a') as output:
                output.write(json.dumps(request) + '\n')
            method = request.get('method')
            if method == 'session/cancel' and held_prompt is not None:
                print(json.dumps({'jsonrpc': '2.0', 'id': held_prompt, 'result': {'stopReason': 'cancelled'}}), flush=True)
                held_prompt = None
            if 'id' not in request: continue
            if method == 'initialize':
                result = {'agentCapabilities': {}}
            elif method == 'session/new':
                result = {'sessionId': 'fixture-session', 'configOptions': [{'id': 'mode', 'name': 'Mode', 'category': 'mode', 'type': 'select', 'currentValue': '\#(consumer.sessionMode)', 'options': [{'value': '\#(consumer.sessionMode)', 'name': 'Fixture'}]}]}
            elif method == 'session/prompt':
                print(json.dumps({'jsonrpc': '2.0', 'method': 'session/update', 'params': {'sessionId': 'fixture-session', 'update': {'sessionUpdate': 'agent_message_chunk', 'fixtureText': os.environ['FIXTURE_RESPONSE']}}}), flush=True)
                if first_prompt and os.environ['OBS_FILE'].endswith('hold.jsonl'):
                    first_prompt = False
                    held_prompt = request['id']
                    continue
                result = {'stopReason': 'end_turn'}
            else:
                result = {}
            print(json.dumps({'jsonrpc': '2.0', 'id': request['id'], 'result': result}), flush=True)
        """#.write(to: script, atomically: true, encoding: .utf8)
        return (directory, observations, FixtureProvider(providerID: consumer.providerID, script: script.path, observations: observations.path, emitsFixtureText: true))
    }
}

private final class StderrDiagnosticRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var lines: [String] {
        lock.withLock { recorded }
    }

    func append(_ line: String) {
        lock.withLock { recorded.append(line) }
    }
}
