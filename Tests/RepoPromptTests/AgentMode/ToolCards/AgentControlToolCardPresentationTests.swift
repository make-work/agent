import AppKit
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import SwiftUI
import XCTest

final class AgentControlToolCardPresentationTests: XCTestCase {
    func testUltraReasoningEffortBuildsBadgeAndIsNotDuplicatedInSubtitle() throws {
        let presentation = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "ultra")))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "ultra")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "Ultra")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning ultra") == true, presentation.subtitle ?? "")
        XCTAssertTrue(presentation.subtitle?.contains("gpt-5.6-sol-ultra") == true, presentation.subtitle ?? "")
    }

    func testRecognizedReasoningEffortBadgeNormalizesXHighAndMax() throws {
        let xhigh = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "xhigh")))
        XCTAssertEqual(xhigh.reasoningBadge?.displayLabel, "XHigh")

        let max = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "max")))
        XCTAssertEqual(max.reasoningBadge?.displayLabel, "Max")
    }

    func testUnknownReasoningEffortBadgeUsesReadableRawFallback() throws {
        let presentation = try XCTUnwrap(AgentRunCardPresentation(resultObject: resultObject(reasoningEffort: "provider_super")))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "provider_super")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "Provider Super")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning provider_super") == true, presentation.subtitle ?? "")
    }

    func testOmittedTimeoutRendersWaitDefaultLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"wait","session_id":"11111111-1111-1111-1111-111111111111"}"#
        )
        XCTAssertEqual(subtitle, "wait • 11111111-1111-1111-1111-111111111111 • wait (default)", subtitle ?? "")
    }

    func testExplicitTimeoutRendersBoundedWaitLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"wait","session_id":"11111111-1111-1111-1111-111111111111","timeout":120}"#
        )
        XCTAssertEqual(subtitle, "wait • 11111111-1111-1111-1111-111111111111 • wait ≤2m", subtitle ?? "")
    }

    func testDetachRendersDetachLabel() {
        let subtitle = ToolCardRouter.callSubtitle(
            for: "agent_run",
            argsJSON: #"{"op":"start","detach":true,"message":"probe"}"#
        )
        XCTAssertEqual(subtitle, "start • detach")
    }

    func testReasoningEffortFallsBackToArgsWhenResultAgentObjectOmitsIt() throws {
        let args = try runArgs([
            "op": "start",
            "model": "gpt-5.6-sol-xhigh",
            "reasoning_effort": "xhigh"
        ])
        let presentation = try XCTUnwrap(AgentRunCardPresentation(
            resultObject: resultObject(reasoningEffort: nil),
            args: args
        ))

        XCTAssertEqual(presentation.reasoningBadge?.rawValue, "xhigh")
        XCTAssertEqual(presentation.reasoningBadge?.displayLabel, "XHigh")
        XCTAssertFalse(presentation.subtitle?.contains("reasoning xhigh") == true, presentation.subtitle ?? "")
    }

    private func resultObject(reasoningEffort: String?) -> [String: Any] {
        var agent: [String: Any] = [
            "id": "codex_exec",
            "name": "Codex",
            "model": "gpt-5.6-sol-ultra"
        ]
        if let reasoningEffort {
            agent["reasoning_effort"] = reasoningEffort
        }
        return [
            "status": "completed",
            "session": ["id": "11111111-1111-1111-1111-111111111111", "name": "Sub-agent"],
            "agent": agent,
            "assistant_text": "Done"
        ]
    }

    private func runArgs(_ object: [String: Any]) throws -> ToolArgsDTOs.AgentRunArgs {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ToolArgsDTOs.AgentRunArgs.self, from: data)
    }
}

final class AgentSessionLinkToolCardPresentationTests: XCTestCase {
    private let firstID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let secondID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    func testEveryTargetOperationShowsTheExplicitTargetBeforeAndAfterCompletion() throws {
        for op in ["wait", "send", "steer", "poll", "read", "respond", "stop", "compact", "snooze_auto_wake", "retire_lane", "set_model", "cancel_pending_send"] {
            let args = #"{"op":"\#(op)","session_id":"\#(firstID)"}"#
            for result in [nil, #"{"session_id":"\#(secondID)"}"#] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result))
                XCTAssertEqual(presentation.jumpSessionID, firstID, op)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "\(op) · Lane A", op)
                XCTAssertEqual(presentation.subtitle(), "\(op) · \(AgentMonitorSessionIDFormatter.short(firstID))", op)
            }
        }
    }

    func testSingleAndMultiTargetArraysAndExplicitCursors() throws {
        for op in ["poll", "wait"] {
            let single = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","session_ids":["\#(firstID)"]}"#))
            XCTAssertEqual(single.jumpSessionID, firstID)
            let multi = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","session_ids":["\#(firstID)","\#(secondID)"]}"#))
            XCTAssertNil(multi.jumpSessionID)
            XCTAssertEqual(multi.subtitle(displayName: "Lane A"), "\(op) · Lane A (+1)")
        }
        let singleCursor = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":[{"session_id":"\#(firstID)","cursor":"w_opaque"}]}"#))
        XCTAssertEqual(singleCursor.jumpSessionID, firstID)
        let multiCursor = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":[{"session_id":"\#(firstID)","cursor":"w_first"},{"session_id":"\#(secondID)","cursor":"w_second"}]}"#))
        XCTAssertNil(multiCursor.jumpSessionID)
        XCTAssertEqual(multiCursor.subtitle(displayName: "Lane A"), "wait · Lane A (+1)")
    }

    func testOpaqueCursorsNeverGuessTargetAndMultiTargetReceiptDoesNotCreateJump() throws {
        let single = #"{"op":"wait","cursors":["w_opaque"]}"#
        let running = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: single))
        XCTAssertNil(running.jumpSessionID)
        XCTAssertEqual(running.subtitle(), "wait")
        let receipt = #"{"result":"timeout","triggered_session_id":null,"targets":[{"session_id":"\#(firstID)","snapshot":{"session_id":"\#(firstID)"}}]}"#
        for result in [receipt, #"{"structuredContent":\#(receipt)}"#] {
            let completed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: single, resultJSON: result))
            XCTAssertEqual(completed.jumpSessionID, firstID)
            XCTAssertEqual(completed.subtitle(displayName: "Lane A"), "wait · Lane A")
        }
        let multi = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"wait","cursors":["w_first","w_second"]}"#, resultJSON: receipt))
        XCTAssertNil(multi.jumpSessionID)
        XCTAssertEqual(multi.subtitle(), "wait · 2 lanes")

        for result in [
            #"{"result":"changed","triggered_session_id":"\#(firstID)","targets":[]}"#,
            #"{"result":"changed","targets":[{"session_id":"\#(firstID)"},{"session_id":"\#(secondID)"}]}"#,
            #"{"result":"changed","targets":[{"session_id":"\#(firstID)"}],"unavailable_session_ids":["\#(secondID)"]}"#,
            #"{"result":"changed","snapshot":{"session_id":"\#(firstID)"}}"#
        ] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: single, resultJSON: result)?.jumpSessionID, result)
        }
    }

    func testExplicitTargetsWithOpaqueWaitCursorsRetainTheirCardinality() throws {
        let singleReceipt = #"{"result":"changed","targets":[{"session_id":"\#(firstID)"}]}"#
        for args in [
            #"{"op":"wait","session_id":"\#(firstID)","cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)"],"cursors":["w_first"]}"#
        ] {
            for receipt in [nil, singleReceipt] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertEqual(presentation.targetCount, 1, args)
                XCTAssertEqual(presentation.jumpSessionID, firstID, args)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "wait · Lane A", args)
            }
        }
        let multiReceipt = #"{"result":"changed","targets":[{"session_id":"\#(firstID)"},{"session_id":"\#(secondID)"}]}"#
        for args in [
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":["w_first","w_second"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":["w_second"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"],"cursors":[{"session_id":"\#(firstID)","cursor":"w_first"},"w_second"]}"#
        ] {
            for receipt in [nil, multiReceipt] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertEqual(presentation.targetCount, 2, args)
                XCTAssertNil(presentation.jumpSessionID, args)
                XCTAssertEqual(presentation.subtitle(displayName: "Lane A"), "wait · Lane A (+1)", args)
            }
        }
    }

    func testConflictingSelectorsCannotProduceSingleTargetJump() throws {
        let result = #"{"session_id":"\#(firstID)"}"#
        for args in [
            #"{"op":"wait","session_id":"\#(firstID)","session_ids":["\#(secondID)"]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[" "]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[42]}"#,
            #"{"op":"wait","session_id":"\#(firstID)","cursors":[{"session_id":"\#(firstID)"}]}"#,
            #"{"op":"wait","session_id":"invalid","cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":[42],"cursors":["w_first"]}"#,
            #"{"op":"wait","session_ids":["\#(firstID)"],"cursors":[{"session_id":"\#(secondID)","cursor":"w_other"}]}"#,
            #"{"op":"wait","session_ids":[],"cursors":["w_first","w_second"]}"#,
            #"{"op":"wait","session_id":" ","cursors":["w_first","w_second"]}"#
        ] {
            for receipt in [nil, result] {
                let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: receipt))
                XCTAssertNil(presentation.jumpSessionID, args)
                XCTAssertEqual(presentation.targetCount, 2, args)
            }
        }
        let matching = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"WAIT","session_ids":["\#(firstID)"],"cursors":[{"session_id":"\#(firstID)","cursor":"w_first"}]}"#))
        XCTAssertEqual(matching.jumpSessionID, firstID)
        XCTAssertEqual(matching.subtitle(displayName: "Lane A"), "wait · Lane A")
        for args in [#"{"op":"wait"}"#, #"{"op":"poll","session_ids":[]}"#, #"{"op":"wait","session_ids":[],"cursors":["w_first"]}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result)?.jumpSessionID, args)
        }
    }

    func testCreateLaneUsesProposedNameThenReturnedIdentityAndSettledName() throws {
        let args = #"{"op":"CREATE_LANE","session_name":"Proposed"}"#
        let running = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args))
        XCTAssertNil(running.jumpSessionID)
        XCTAssertEqual(running.subtitle(), "create_lane · Proposed")
        let completed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: args,
            resultJSON: #"{"structuredContent":{"result":"created","session_id":"\#(firstID)","session_name":"Actual"}}"#
        ))
        XCTAssertEqual(completed.jumpSessionID, firstID)
        XCTAssertEqual(completed.subtitle(), "create_lane · Actual")
        XCTAssertEqual(completed.subtitle(displayName: "Renamed"), "create_lane · Renamed")
        let rejected = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: #"{"session_id":"\#(firstID)"}"#, toolIsError: true))
        XCTAssertNil(rejected.jumpSessionID)
        let failedReceipt = #"{"status":"failed","session_id":"\#(firstID)"}"#
        for result in [failedReceipt, #"{"structuredContent":\#(failedReceipt)}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: result)?.jumpSessionID)
        }
        let oldRead = AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read"}"#, resultJSON: #"{"session_id":"\#(firstID)"}"#)
        XCTAssertEqual(oldRead?.jumpSessionID, firstID)
    }

    func testAttentionAndTargetlessOperations() throws {
        let attention = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"request_attention","observer_session_id":"\#(firstID)"}"#))
        XCTAssertEqual(attention.jumpSessionID, firstID)
        XCTAssertEqual(attention.subtitle(displayName: "Observer"), "request_attention · Observer")
        for op in ["request_attention", "list", "set_waiting_on", "future_op"] {
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"\#(op)","summary":"Working"}"#, resultJSON: #"{"session_id":"\#(firstID)"}"#))
            XCTAssertNil(presentation.jumpSessionID)
            XCTAssertEqual(presentation.subtitle(), op)
        }

        let peersList = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"list","view":"peers"}"#))
        XCTAssertNil(peersList.jumpSessionID)
        XCTAssertEqual(peersList.subtitle(), "list · peers")

        let peerMsgPending = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"hi"}"#
        ))
        XCTAssertEqual(peerMsgPending.jumpSessionID, firstID)
        XCTAssertNil(peerMsgPending.outcomeLabel)
        XCTAssertEqual(peerMsgPending.subtitle(displayName: "Peer A"), "message · Peer A")

        let peerMsgSent = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"hi"}"#,
            resultJSON: #"{"structuredContent":{"result":"accepted","accepted":true,"session_id":"\#(firstID)"}}"#
        ))
        XCTAssertEqual(peerMsgSent.jumpSessionID, firstID)
        XCTAssertEqual(peerMsgSent.outcomeKind, .messageSent)
        XCTAssertEqual(peerMsgSent.outcomeLabel, "sent")
        XCTAssertEqual(peerMsgSent.subtitle(displayName: "Peer A"), "message (sent) · Peer A")

        let peerMsgRefused = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"hi"}"#,
            resultJSON: #"{"structuredContent":{"result":"message_pending","accepted":false}}"#
        ))
        XCTAssertEqual(peerMsgRefused.jumpSessionID, firstID)
        XCTAssertEqual(peerMsgRefused.outcomeLabel, "refused")
        XCTAssertEqual(peerMsgRefused.subtitle(displayName: "Peer A"), "message (refused) · Peer A")

        let peerMsgError = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"hi"}"#,
            resultJSON: #"{"error":"unavailable"}"#,
            toolIsError: true
        ))
        XCTAssertEqual(peerMsgError.jumpSessionID, firstID)
        XCTAssertEqual(peerMsgError.outcomeLabel, "refused")
    }

    func testMessageOperationsDiscloseTheirMessageTextOnlyWhenPresent() throws {
        let message = "Please run the checks.\nThen report back."
        for op in ["message", "message_overseer", "send", "steer", "create_lane"] {
            let args = switch op {
            case "create_lane":
                #"{"op":"\#(op)","session_name":"Lane","message":"Please run the checks.\nThen report back."}"#
            case "message_overseer":
                #"{"op":"\#(op)","message":"Please run the checks.\nThen report back."}"#
            default:
                #"{"op":"\#(op)","session_id":"\#(firstID)","message":"Please run the checks.\nThen report back."}"#
            }
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args), op)
            XCTAssertTrue(presentation.hasMessage, op)
            XCTAssertEqual(AgentSessionLinkCardPresentation.messageText(argsJSON: args), message, op)
        }
    }

    func testRowsWithoutMessageTextUseResultDisclosureInstead() throws {
        for (args, label) in [
            (#"{"op":"read","session_id":"\#(firstID)"}"#, "read has no message"),
            (#"{"op":"message","session_id":"\#(firstID)"}"#, "message missing"),
            (#"{"op":"send","session_id":"\#(firstID)","message":"   \n"}"#, "blank message"),
            (#"{"op":"message_overseer","message":42}"#, "non-string message"),
            (#"{"op":"read","session_id":"\#(firstID)","message":"not sent"}"#, "wrong operation")
        ] {
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args), label)
            XCTAssertFalse(presentation.hasMessage, label)
            XCTAssertNil(AgentSessionLinkCardPresentation.messageText(argsJSON: args), label)
        }
        XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: nil, resultJSON: #"{"status":"completed"}"#))
        XCTAssertNil(AgentSessionLinkCardPresentation.messageText(argsJSON: nil))

        let readSuccess = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"read","session_id":"\#(firstID)"}"#,
            resultJSON: #"{"session_id":"\#(firstID)","snapshot":{"items":[]}}"#,
            isError: false
        )
        let readFailure = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"read","session_id":"\#(firstID)"}"#,
            resultJSON: #"{"error":"link_revoked"}"#,
            isError: true
        )
        let messageFailure = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"message","session_id":"\#(firstID)"}"#,
            resultJSON: #"{"result":"message_pending","accepted":false}"#,
            isError: false
        )
        let summaryOnly = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"read","session_id":"\#(firstID)"}"#,
            resultJSON: #"{"status":"completed","summary_only":true}"#,
            isError: false
        )
        for item in [readSuccess, readFailure, messageFailure] {
            XCTAssertFalse(try XCTUnwrap(AgentSessionLinkCardPresentation.build(
                argsJSON: item.toolArgsJSON, resultJSON: item.toolResultJSON, toolIsError: item.toolIsError
            )).hasMessage)
            XCTAssertTrue(toolResultHasPayload(item), item.toolResultJSON ?? "")
        }
        XCTAssertFalse(toolResultHasPayload(summaryOnly))
    }

    func testMalformedOrMissingPayloadAndNameFallback() throws {
        for args in [nil, "not JSON", "[]", "{}", #"{"op":1}"#, #"{"op":" "}"#] {
            XCTAssertNil(AgentSessionLinkCardPresentation.build(argsJSON: args))
        }
        for args in [#"{"op":"wait","session_id":"invalid"}"#, #"{"op":"wait","session_ids":[42]}"#, #"{"op":"wait","cursors":[{}]}"#] {
            let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: args, resultJSON: "broken"))
            XCTAssertNil(presentation.jumpSessionID)
            XCTAssertEqual(presentation.subtitle(), "wait")
        }
        let single = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read","session_id":"\#(firstID)"}"#))
        XCTAssertEqual(single.subtitle(displayName: "  "), "read · \(AgentMonitorSessionIDFormatter.short(firstID))")
        let nested = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"read"}"#, resultJSON: #"{"snapshot":{"session_id":"\#(firstID)"}}"#))
        XCTAssertNil(nested.jumpSessionID)
    }

    func testRouterRecognizesSessionLinkAndProducesCallSubtitle() {
        XCTAssertTrue(ToolCardRouter.knownResultTools.contains("agent_session_link"))
        let args = #"{"op":"wait","session_id":"\#(firstID)"}"#
        for tool in ["agent_session_link", "functions.agent_session_link"] {
            XCTAssertEqual(ToolCardRouter.callSubtitle(for: tool, argsJSON: args), "wait · \(AgentMonitorSessionIDFormatter.short(firstID))")
        }
        XCTAssertEqual(ToolCardRouter.callSubtitle(for: "agent_session_link", argsJSON: #"{"op":"list"}"#), "list")
        XCTAssertNil(ToolCardRouter.callSubtitle(for: "agent_session_link", argsJSON: "invalid"))
    }

    func testSingleTargetSubtitleSegmentsMakeOnlyTheNameLink() throws {
        let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)"}"#
        ))
        let segments = presentation.subtitleSegments(displayName: "  Lane A  ")

        XCTAssertEqual(segments.plainText, "send ·")
        let link = try XCTUnwrap(segments.link)
        XCTAssertEqual(link.sessionID, firstID)
        XCTAssertEqual(link.label, "Lane A")
        XCTAssertEqual(presentation.subtitle(displayName: "  Lane A  "), "send · Lane A")
    }

    func testSingleTargetSubtitleSegmentFallsBackToShortIdentifier() throws {
        let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)"}"#
        ))
        for displayName in [nil, "   "] {
            let link = try XCTUnwrap(presentation.subtitleSegments(displayName: displayName).link)
            XCTAssertEqual(link.sessionID, firstID)
            XCTAssertEqual(link.label, AgentMonitorSessionIDFormatter.short(firstID))
        }
    }

    func testSubtitleSegmentsStayPlainWithoutASingleTarget() throws {
        let multi = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"wait","session_ids":["\#(firstID)","\#(secondID)"]}"#
        ))
        let multiSegments = multi.subtitleSegments(displayName: "Lane A")
        XCTAssertNil(multiSegments.link)
        XCTAssertEqual(multiSegments.plainText, "wait · Lane A (+1)")

        let pendingCreate = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"create_lane","session_name":"Proposed"}"#
        ))
        let createSegments = pendingCreate.subtitleSegments()
        XCTAssertNil(createSegments.link)
        XCTAssertEqual(createSegments.plainText, "create_lane · Proposed")

        let targetless = try XCTUnwrap(AgentSessionLinkCardPresentation.build(argsJSON: #"{"op":"list"}"#))
        let targetlessSegments = targetless.subtitleSegments()
        XCTAssertNil(targetlessSegments.link)
        XCTAssertEqual(targetlessSegments.plainText, "list")
    }

    func testCreateLaneLinkUsesReceiptNameAndLiveRename() throws {
        let completed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"create_lane","session_name":"Proposed"}"#,
            resultJSON: #"{"structuredContent":{"result":"created","session_id":"\#(firstID)","session_name":"Actual"}}"#
        ))
        let initialLink = try XCTUnwrap(completed.subtitleSegments().link)
        XCTAssertEqual(initialLink.label, "Actual")

        let renamedLink = try XCTUnwrap(completed.subtitleSegments(displayName: "Renamed").link)
        XCTAssertEqual(renamedLink.label, "Renamed")

        let blankLiveNameLink = try XCTUnwrap(completed.subtitleSegments(displayName: "  ").link)
        XCTAssertEqual(blankLiveNameLink.label, "Actual")
    }

    func testSubtitleLinkTooltipAndAccessibilityStrings() throws {
        let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)"}"#
        ))
        let link = try XCTUnwrap(presentation.subtitleSegments(displayName: "Lane A").link)

        XCTAssertEqual(link.tooltip, "Open session “Lane A” (\(firstID.uuidString))")
        XCTAssertEqual(link.accessibilityLabel, "Open agent session Lane A")
        XCTAssertEqual(link.accessibilityValue, "Session ID \(firstID.uuidString)")
    }

    func testToolCardDistinguishesQueuedAttentionTaskAssignedAndRefusedWithoutClaimingLivePermission() throws {
        // 1. Accepted message reads sent (never says "delivered")
        let msgSent = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"sync"}"#,
            resultJSON: #"{"structuredContent":{"result":"accepted","accepted":true}}"#
        ))
        XCTAssertEqual(msgSent.outcomeKind, .messageSent)
        XCTAssertEqual(msgSent.outcomeLabel, "sent")
        XCTAssertEqual(msgSent.subtitle(displayName: "Peer A"), "message (sent) · Peer A")
        XCTAssertFalse(msgSent.subtitle(displayName: "Peer A").lowercased().contains("deliver"))
        XCTAssertEqual(msgSent.jumpSessionID, firstID)

        // 2. Inverse message_overseer accepted with receipt observer_session_id navigation
        let inverseSent = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message_overseer","message":"done"}"#,
            resultJSON: #"{"structuredContent":{"result":"accepted","accepted":true,"observer_session_id":"\#(secondID)"}}"#
        ))
        XCTAssertEqual(inverseSent.outcomeKind, .messageSent)
        XCTAssertEqual(inverseSent.outcomeLabel, "sent")
        XCTAssertEqual(inverseSent.subtitle(displayName: "Coordinator"), "message_overseer (sent) · Coordinator")
        XCTAssertEqual(inverseSent.jumpSessionID, secondID)

        // 3. Attention requested
        let attention = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"request_attention","observer_session_id":"\#(firstID)"}"#,
            resultJSON: #"{"structuredContent":{"result":"accepted","accepted":true}}"#
        ))
        XCTAssertEqual(attention.outcomeKind, .attentionRequested)
        XCTAssertEqual(attention.outcomeLabel, "attention requested")
        XCTAssertEqual(attention.subtitle(displayName: "Coordinator"), "request_attention (attention requested) · Coordinator")
        XCTAssertEqual(attention.jumpSessionID, firstID)

        // 4. Task assigned via steer
        let steerAssigned = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"run checks"}"#,
            resultJSON: #"{"structuredContent":{"delivery_state":"sent","session_id":"\#(firstID)"}}"#
        ))
        XCTAssertEqual(steerAssigned.outcomeKind, .taskAssigned)
        XCTAssertEqual(steerAssigned.outcomeLabel, "task assigned")
        XCTAssertEqual(steerAssigned.subtitle(displayName: "Worker"), "steer (task assigned) · Worker")
        XCTAssertEqual(steerAssigned.jumpSessionID, firstID)

        // 5. Refusal across message, attention, and steer
        let steerRefused = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"run"}"#,
            resultJSON: #"{"structuredContent":{"result":"refused","accepted":false}}"#
        ))
        XCTAssertEqual(steerRefused.outcomeKind, .refused)
        XCTAssertEqual(steerRefused.outcomeLabel, "refused")

        let attentionRefused = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"request_attention","observer_session_id":"\#(firstID)"}"#,
            resultJSON: #"{"error":"no_observer"}"#,
            toolIsError: true
        ))
        XCTAssertEqual(attentionRefused.outcomeKind, .refused)
        XCTAssertEqual(attentionRefused.outcomeLabel, "refused")

        // 6. Cached cross-session attribution badge never calls a peer a manager or claims live rights
        let badge = AgentCrossSessionAttributionBadgePresentation.make(
            attribution: AgentCrossSessionAttribution(
                sourceSessionID: firstID,
                sourceName: "Peer A",
                linkID: secondID
            )
        )
        XCTAssertEqual(badge.label, "From Peer A")
        XCTAssertEqual(badge.iconSystemName, "link")
        XCTAssertFalse(badge.detail.lowercased().contains("overseeing"))
        XCTAssertFalse(badge.detail.lowercased().contains("manager"))
        XCTAssertTrue(badge.detail.contains("does not indicate current permissions"))
        XCTAssertTrue(badge.detail.contains(firstID.uuidString))
    }

    func testSubtitleLinkTreatsLiteralSeparatorAndMarkdownCharactersAsPlainText() throws {
        let presentation = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)"}"#
        ))
        let label = "Alpha · *Beta*"
        let segments = presentation.subtitleSegments(displayName: label)

        XCTAssertEqual(segments.link?.label, label)
        XCTAssertEqual(presentation.subtitle(displayName: label), "send · \(label)")
    }

    func testQueuedSteerStatesAndRealRefusalCodesAreClassifiedTruthfully() throws {
        // 1. queued_interrupt and queued_follow_up are queued, never described as delivered/task assigned
        let queuedInterrupt = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"pivot"}"#,
            resultJSON: #"{"structuredContent":{"result":"delivered","delivery_state":"queued_interrupt"}}"#
        ))
        XCTAssertEqual(queuedInterrupt.outcomeKind, .messageQueued)
        XCTAssertEqual(queuedInterrupt.outcomeLabel, "queued (interrupt)")

        let queuedFollowUp = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"afterwards"}"#,
            resultJSON: #"{"structuredContent":{"result":"delivered","delivery_state":"queued_follow_up"}}"#
        ))
        XCTAssertEqual(queuedFollowUp.outcomeKind, .messageQueued)
        XCTAssertEqual(queuedFollowUp.outcomeLabel, "queued (follow-up)")

        // 2. Real wire refusal codes and delivered:false / run_start_failed classify as refused
        let runStartFailed = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"go"}"#,
            resultJSON: #"{"structuredContent":{"result":"delivered","delivery_state":"run_start_failed"}}"#
        ))
        XCTAssertEqual(runStartFailed.outcomeKind, .refused)
        XCTAssertEqual(runStartFailed.outcomeLabel, "refused")

        let managementDenied = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"go"}"#,
            resultJSON: #"{"structuredContent":{"result":"management_not_granted"}}"#
        ))
        XCTAssertEqual(managementDenied.outcomeKind, .refused)
        XCTAssertEqual(managementDenied.outcomeLabel, "refused")

        let sendBlocked = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)","message":"go"}"#,
            resultJSON: #"{"structuredContent":{"result":"target_not_idle","delivered":false}}"#
        ))
        XCTAssertEqual(sendBlocked.outcomeKind, .refused)
        XCTAssertEqual(sendBlocked.outcomeLabel, "refused")

        // Exact payload emitted by AgentSessionLinkResponseRenderer.queuedValue has result:"queued"
        // with delivered:false and must classify as queued, never refused.
        let sendQueuedPayload = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)","message":"next turn"}"#,
            resultJSON: #"{"structuredContent":{"result":"queued","session_id":"\#(firstID)","delivered":false,"replaced":false,"duplicate":false,"detail":"Queued for next turn."}}"#
        ))
        XCTAssertEqual(sendQueuedPayload.outcomeKind, .messageQueued)
        XCTAssertEqual(sendQueuedPayload.outcomeLabel, "queued")
        XCTAssertEqual(sendQueuedPayload.subtitle(displayName: "Worker"), "send (queued) · Worker")

        for op in ["message", "message_overseer"] {
            let queuedMessage = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
                argsJSON: #"{"op":"\#(op)","session_id":"\#(firstID)","message":"next turn"}"#,
                resultJSON: #"{"structuredContent":{"result":"queued","session_id":"\#(firstID)"}}"#
            ))
            XCTAssertEqual(queuedMessage.outcomeKind, .messageQueued, op)
            XCTAssertEqual(queuedMessage.outcomeLabel, "queued", op)
            XCTAssertFalse(queuedMessage.subtitle(displayName: "Worker").lowercased().contains("deliver"), op)
            for (state, expectedLabel) in [
                ("queued", "queued"),
                ("queued_follow_up", "queued (follow-up)"),
                ("queued_interrupt", "queued (interrupt)")
            ] {
                let stateQueued = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
                    argsJSON: #"{"op":"\#(op)","session_id":"\#(firstID)","message":"next turn"}"#,
                    resultJSON: #"{"structuredContent":{"result":"accepted","delivery_state":"\#(state)"}}"#
                ))
                XCTAssertEqual(stateQueued.outcomeKind, .messageQueued, op + " " + state)
                XCTAssertEqual(stateQueued.outcomeLabel, expectedLabel, op + " " + state)
            }
        }

        let steerQueuedWithDeliveredFalse = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"steer","session_id":"\#(firstID)","message":"follow up"}"#,
            resultJSON: #"{"structuredContent":{"result":"queued","delivery_state":"queued_follow_up","delivered":false}}"#
        ))
        XCTAssertEqual(steerQueuedWithDeliveredFalse.outcomeKind, .messageQueued)
        XCTAssertEqual(steerQueuedWithDeliveredFalse.outcomeLabel, "queued (follow-up)")

        for (state, expectedLabel) in [
            ("queued", "queued"),
            ("queued_follow_up", "queued (follow-up)"),
            ("queued_interrupt", "queued (interrupt)")
        ] {
            let sendQueued = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
                argsJSON: #"{"op":"send","session_id":"\#(firstID)","message":"next"}"#,
                resultJSON: #"{"structuredContent":{"delivery_state":"\#(state)","session_id":"\#(firstID)"}}"#
            ))
            XCTAssertEqual(sendQueued.outcomeKind, .messageQueued, state)
            XCTAssertEqual(sendQueued.outcomeLabel, expectedLabel, state)
        }

        let sendQueuedRejected = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"send","session_id":"\#(firstID)","message":"blocked"}"#,
            resultJSON: #"{"structuredContent":{"result":"queued","accepted":false,"delivered":false}}"#
        ))
        XCTAssertEqual(sendQueuedRejected.outcomeKind, .refused)
        XCTAssertEqual(sendQueuedRejected.outcomeLabel, "refused")

        let peerRateLimited = try XCTUnwrap(AgentSessionLinkCardPresentation.build(
            argsJSON: #"{"op":"message","session_id":"\#(firstID)","message":"ping"}"#,
            resultJSON: #"{"structuredContent":{"result":"rate_limited"}}"#
        ))
        XCTAssertEqual(peerRateLimited.outcomeKind, .refused)
        XCTAssertEqual(peerRateLimited.outcomeLabel, "refused")
    }
}

@MainActor
final class AgentSessionLinkToolCardActivationTests: XCTestCase {
    private final class ActivationRecorder {
        var press: (() -> Void)?
        var navigatedIDs: [UUID] = []
    }

    private struct ActivationStyle: PrimitiveButtonStyle {
        let recorder: ActivationRecorder
        let onMount: () -> Void

        func makeBody(configuration: Configuration) -> some View {
            PlainButtonStyle().makeBody(configuration: configuration)
                .onAppear {
                    recorder.press = { configuration.trigger() }
                    onMount()
                }
        }
    }

    func testPendingCardNameActivationNavigatesToExplicitTargetOnce() async throws {
        let target = UUID()
        let item = AgentChatItem.toolCall(name: "agent_session_link", argsJSON: #"{"op":"send","session_id":"\#(target)"}"#)
        try await assertNameActivation(item, target: target)
    }

    func testCompletedCardNameActivationNavigatesWithoutTogglingDisclosure() async throws {
        let target = UUID()
        let item = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"send","session_id":"\#(target)"}"#,
            resultJSON: #"{"session_id":"\#(UUID())"}"#,
            isError: false
        )
        try await assertNameActivation(item, target: target)
    }

    func testMessageCardNameActivationNavigatesWithoutTogglingDisclosure() async throws {
        let target = UUID()
        let item = AgentChatItem.toolResult(
            name: "agent_session_link",
            argsJSON: #"{"op":"message","session_id":"\#(target)","message":"Hello"}"#,
            resultJSON: #"{"structuredContent":{"result":"accepted","accepted":true}}"#,
            isError: false
        )
        try await assertNameActivation(item, target: target)
    }

    func testReadOnlySessionLinksDoNotMountWindowNavigation() async {
        let target = UUID()
        let args = #"{"op":"send","session_id":"\#(target)"}"#
        let items: [AgentChatItem] = [
            .toolCall(name: "agent_session_link", argsJSON: args),
            .toolResult(name: "agent_session_link", argsJSON: args, resultJSON: #"{"status":"success"}"#, isError: false)
        ]
        for item in items {
            // Measuring a detached host need not create the button body. Mount both
            // routes together and wait for a positive signal from each subtree.
            let live = ActivationRecorder()
            let retained = ActivationRecorder()
            let linkMounted = expectation(description: "Live session link mounted")
            let historyMounted = expectation(description: "Retained card mounted")
            let host = NSHostingView(
                rootView: VStack {
                    AgentMessageBubble(item: item, windowID: 0, isReadOnly: true)
                        .environment(\.agentSessionLinkButtonStyle, ActivationStyle(recorder: retained) {
                            XCTFail("Retained history mounted a session navigation button")
                        })
                        .onAppear { historyMounted.fulfill() }
                    AgentMessageBubble(item: item, windowID: 0)
                        .environment(\.agentSessionLinkButtonStyle, ActivationStyle(recorder: live) {
                            linkMounted.fulfill()
                        })
                }
                .frame(width: 640, alignment: .leading)
            )
            let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer {
                live.press = nil
                retained.press = nil
                window.contentView = nil
                window.close()
            }
            host.layoutSubtreeIfNeeded()
            await fulfillment(of: [historyMounted, linkMounted], timeout: 3)
            XCTAssertNotNil(live.press)
            XCTAssertNil(retained.press)
        }
    }

    private func assertNameActivation(_ item: AgentChatItem, target: UUID) async throws {
        let recorder = ActivationRecorder()
        let mounted = expectation(description: "Session name Button mounted in the routed card")
        let navigated = expectation(description: "Session name Button requested navigation")
        let scope = AgentTranscriptDisclosureScope(store: AgentTranscriptUIStore(), workspaceID: nil, tabID: UUID(), itemID: item.id)
        let card = item.kind == .toolCall ? ToolCardRouter.callView(for: item) : ToolCardRouter.resultView(for: item)
        let host = NSHostingView(
            rootView: card
                .environment(\.agentSessionLinkButtonStyle, ActivationStyle(recorder: recorder) { mounted.fulfill() })
                .environment(\.navigateToLoadedAgentSession) { id in
                    recorder.navigatedIDs.append(id)
                    navigated.fulfill()
                }
                .environment(\.agentTranscriptDisclosureScope, scope)
                .frame(width: 640, alignment: .leading)
        )
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            recorder.press = nil
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        await fulfillment(of: [mounted], timeout: 3)
        let press = try XCTUnwrap(recorder.press)
        XCTAssertFalse(scope.hasChoice(for: "UnknownToolResultCard"))
        press()
        await fulfillment(of: [navigated], timeout: 3)
        XCTAssertEqual(recorder.navigatedIDs, [target])
        XCTAssertFalse(scope.hasChoice(for: "UnknownToolResultCard"), "Name activation must not toggle disclosure")
    }
}
