#if DEBUG
    import Foundation
    @testable import RepoPromptACPProviders
    import RepoPromptDomainRuntime
    import XCTest

    /// Synthetic protocol fixtures, not a qualification of an installed provider version.
    final class AntigravityToolObservationTests: XCTestCase {
        private typealias Evidence = AIStreamResult.AntigravityToolEvidence
        private let toolName = "mcp_RepoPromptCE_self_noop"
        private let ack = #"{"result":"done"}"#
        private var start: [String: Any] {
            ["sessionUpdate": "tool_call", "toolCallId": "one", "name": toolName, "status": "in_progress"]
        }

        private func update(_ status: String, id: String = "one") -> [String: Any] {
            ["sessionUpdate": "tool_call_update", "toolCallId": id, "status": status]
        }

        private func observe(
            _ updates: [[String: Any]], session: String? = "current", replay: Bool = false,
            active: Bool = true, drop: Bool = false
        ) async throws -> (rows: [AIStreamResult], inventory: ACPAgentSessionController.ToolInventory) {
            let controller = try ACPAgentSessionControllerHostTests.observationController(dropNormalizedEvents: drop)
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

        private func expected(_ phase: Evidence.Phase, named: Bool = false, id: String = "one") -> Evidence {
            .selfNoop(rawID: Data(id.utf8), invocationID: ACPRuntimeEventParsing.stableInvocationUUID(rawValue: id), phase: phase, hasQualifiedName: named)
        }

        func testQualifiedLifecycleCarriesOneObservationPerRowAndPreservesUsage() async throws {
            var call = start
            call["status"] = "pending"
            call["title"] = "Run \(toolName)"
            call["kind"] = "other"
            call["rawInput"] = ["toolSummary": "arbitrary metadata"]
            call["args"] = call["rawInput"]
            var done = call
            done["sessionUpdate"] = "tool_call_update"
            done["status"] = "completed"
            done["rawOutput"] = ack
            done["content"] = [["type": "content", "content": ["type": "text", "text": ack]]]
            let (rows, inventory) = try await observe([
                call, update("pending"), update("in_progress"), done,
                ["sessionUpdate": "usage_update", "used": 7, "size": 100]
            ])
            XCTAssertEqual(inventory, .empty)
            XCTAssertEqual(rows.map(\.type), ["tool_call", "tool_result", "tool_result", "tool_result", "usage"])
            XCTAssertEqual(rows.compactMap(\.antigravityToolEvidence), [
                expected(.start(.pending), named: true), expected(.update(.pending)),
                expected(.update(.inProgress)), expected(.completed(hasAcknowledgement: true), named: true)
            ])
            XCTAssertEqual(rows.first?.toolName, "mcp__RepoPromptCE__self_noop")
            XCTAssertEqual(rows.dropFirst(3).first?.toolResultJSON, ack)
            XCTAssertEqual(rows.last?.contextUsedTokens, 7)
        }

        func testInProgressStartPreservesBackwardPendingTransitionForAttemptOwner() async throws {
            var unspecified = start
            unspecified["status"] = nil
            let (rows, _) = try await observe([start, update("pending"), unspecified])
            XCTAssertEqual(rows.compactMap(\.antigravityToolEvidence), [
                expected(.start(.inProgress), named: true), expected(.update(.pending)), expected(.start(nil), named: true)
            ])
        }

        func testNativeInputsAllowOnlyEmptyOrMatchingSummaryObjects() async throws {
            let summary = ["toolSummary": "arbitrary"]
            let empty: [String: String] = [:]
            let valid: [[String: Any]] = [
                [:], ["args": empty], ["rawInput": empty], ["rawInput": summary], ["args": summary], ["rawInput": summary, "args": summary]
            ]
            let invalid: [[String: Any]] = [
                ["rawInput": summary, "args": empty], ["rawInput": empty, "args": summary],
                ["rawInput": ["toolSummary": "é"], "args": ["toolSummary": "e\u{301}"]]
            ]
            let packets = (valid + invalid).map { start.merging($0) { _, value in value } }
            let (rows, _) = try await observe(packets)
            XCTAssertEqual(
                rows.compactMap(\.antigravityToolEvidence),
                Array(repeating: expected(.start(.inProgress), named: true), count: valid.count) + Array(repeating: Evidence.rejected, count: invalid.count)
            )
        }

        func testSparseCompletionDoesNotTurnSynthesizedStatusIntoAcknowledgement() async throws {
            let (rows, inventory) = try await observe([start, update("completed")])
            XCTAssertEqual(inventory, .empty)
            XCTAssertEqual(rows.last?.antigravityToolEvidence, expected(.completed(hasAcknowledgement: false)))
            XCTAssertNotNil(rows.last?.toolResultJSON)
            XCTAssertEqual(rows.last?.toolInvocationID, rows.first?.toolInvocationID)
        }

        func testRejectsImpostorsConflictsAndMalformedLifecycleWithoutLosingOrdinaryResults() async throws {
            var titleOnly = start
            titleOnly["name"] = nil
            titleOnly["title"] = toolName
            var missingID = start
            missingID["toolCallId"] = nil
            let changes: [[String: Any]] = [
                ["name": "self_noop"], ["name": "mcp_RepoPromptCE_other_self_noop"], ["name": "mcp_other_self_noop"],
                ["toolName": "other"], ["title": "other"], ["status": "completed"], ["status": NSNull()],
                ["toolCallId": ""], ["toolCallId": " one"], ["toolCallId": "a\u{0}b"], ["toolCallId": String(repeating: "é", count: 129)],
                ["rawInput": ["toolSummary": 1]], ["args": ["extra": "value"]], ["rawInput": ["toolSummary": "", "x": ""]],
                ["args": ["toolSummary": "one"], "rawInput": ["toolSummary": "two"]], ["rawInput": NSNull()],
                ["rawOutput": ack], ["_meta": [:] as [String: String]]
            ]
            let conflicts: [[String: Any]] = [
                ["rawOutput": "{}"], ["rawOutput": ack, "isError": true], ["rawOutput": ack, "content": ["other"]],
                ["rawOutput": #"{"result":"done","extra":1}"#], ["name": "self_noop"]
            ]
            let invalid = changes.map { start.merging($0) { _, value in value } }
                + conflicts.map { update("completed").merging($0) { _, value in value } }
                + [titleOnly, missingID, update("unknown"), update("cancelled"), update("failed")]
            let (rows, inventory) = try await observe(invalid)
            XCTAssertEqual(rows.compactMap(\.antigravityToolEvidence), Array(repeating: Evidence.rejected, count: invalid.count))
            XCTAssertEqual(rows.last?.type, "tool_result")
            XCTAssertEqual(rows.last?.toolIsError, true)
            XCTAssertEqual(inventory, .uncertain)
        }

        func testLoadReplayUpdatesByteExactInventoryButCannotDeclare() async throws {
            var call = start
            call["toolCallId"] = "é"
            for (id, balanced) in [("é", true), ("e\u{301}", false)] {
                let packets = [call, update("completed", id: id)]
                let replay = try await observe(packets, replay: true)
                XCTAssertTrue(replay.rows.isEmpty)
                XCTAssertEqual(replay.inventory, balanced ? .empty : .open)
                let live = try await observe(packets)
                XCTAssertEqual(live.rows.first?.antigravityToolEvidence, expected(.start(.inProgress), named: true, id: "é"))
                XCTAssertEqual(live.rows.last?.antigravityToolEvidence, expected(.completed(hasAcknowledgement: false), id: id))
            }
            let malformed = try await observe([start, ["sessionUpdate": "tool_call_update", "status": "completed"]], replay: true)
            XCTAssertTrue(malformed.rows.isEmpty)
            XCTAssertEqual(malformed.inventory, .uncertain)
        }

        func testForeignMissingAndInactiveSessionsCannotDeclare() async throws {
            for session: String? in ["other", nil] {
                let observed = try await observe([start], session: session)
                XCTAssertEqual(observed.rows.compactMap(\.antigravityToolEvidence), [.rejected])
            }
            let inactive = try await observe([start], active: false)
            XCTAssertTrue(inactive.rows.compactMap(\.antigravityToolEvidence).isEmpty)
            XCTAssertEqual(inactive.inventory, .open)
        }

        func testDroppedSparseTransitionSurvivesOnceButLostStartAndUnknownStatusVeto() async throws {
            var withOutput = update("completed")
            withOutput["rawOutput"] = ack
            let packets = [start, update("pending"), update("in_progress"), update("unknown"), update("completed"), withOutput]
            let (rows, _) = try await observe(packets, drop: true)
            XCTAssertEqual(rows.map(\.type), Array(repeating: "event", count: packets.count))
            XCTAssertEqual(rows.compactMap(\.antigravityToolEvidence), [
                .rejected, expected(.update(.pending)), expected(.update(.inProgress)), .rejected, expected(.completed(hasAcknowledgement: false)), .rejected
            ])
            XCTAssertTrue(rows.allSatisfy { $0.text == nil && $0.toolInvocationID == nil })
        }

        func testDroppedNonemptyMessageVetoesWithoutDuplicatingDeliveredText() async throws {
            let messages: [[String: Any]] = [
                ["sessionUpdate": "agent_message_chunk", "content": ""],
                ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": " \n"]],
                ["sessionUpdate": "agent_message_chunk", "content": [["type": "text", "text": ""], ["type": "text", "text": "\u{200B}"]]]
            ]
            let dropped = try await observe(messages, drop: true)
            XCTAssertEqual(dropped.rows.compactMap(\.antigravityQuietEvidence), [.rejectedMessage, .rejectedMessage])
            let delivered = try await observe(messages)
            XCTAssertEqual(delivered.rows.map(\.text), [" \n", "\u{200B}"])
            XCTAssertTrue(delivered.rows.compactMap(\.antigravityQuietEvidence).isEmpty)
        }
    }
#endif
