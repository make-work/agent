import Foundation
@testable import RepoPromptAgentRuntime
import XCTest

final class AgentTranscriptNoopConclusionFoldingTests: XCTestCase {
    private func bashPair(base: Int, label: String) -> [AgentChatItem] {
        let invocationID = UUID()
        let call = AgentChatItem(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: Double(base + 1)),
            kind: .toolCall,
            text: "",
            toolName: "bash",
            toolInvocationID: invocationID,
            toolArgsJSON: #"{"command":"echo \#(label)"}"#,
            sequenceIndex: base
        )
        let result = AgentChatItem(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: Double(base + 2)),
            kind: .toolResult,
            text: label,
            toolName: "bash",
            toolInvocationID: invocationID,
            toolResultJSON: #"{"stdout":"\#(label)"}"#,
            sequenceIndex: base + 1
        )
        return [call, result]
    }

    private func toolHeavyFollowUpTurn(base: Int, toolCount: Int = 9) -> [AgentChatItem] {
        var items: [AgentChatItem] = [
            AgentChatItem(
                id: UUID(),
                timestamp: Date(timeIntervalSince1970: Double(base)),
                kind: .user,
                text: "Follow-up task",
                sequenceIndex: base
            )
        ]
        for index in 0 ..< toolCount {
            items += bashPair(base: base + 1 + index * 2, label: "later-\(index)")
        }
        items.append(AgentChatItem(
            id: UUID(),
            timestamp: Date(timeIntervalSince1970: Double(base + 1 + toolCount * 2)),
            kind: .assistant,
            text: "Follow-up complete.",
            sequenceIndex: base + 1 + toolCount * 2
        ))
        return items
    }

    func testUncertifiedNoopCheckInDoesNotFoldEarlierAnswerIntoRanCommands() throws {
        let request = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Ship Build 79", sequenceIndex: 0)
        let preamble = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 2), kind: .assistant, text: "Running release script.", sequenceIndex: 1)
        let tools = bashPair(base: 2, label: "build") + bashPair(base: 4, label: "notarize")
        let answer = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 10), kind: .assistant, text: "Build 79 is out and notarized.", sequenceIndex: 6)
        let marker = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 11), kind: .system, text: AgentLaneUpdateDisplayAttribution.canonicalSystemText, sequenceIndex: 7)
        let thinking = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 12), kind: .thinking, text: "Nothing needs action.", sequenceIndex: 8)
        let noop = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 13), kind: .assistant, text: "[rp:noop]", sequenceIndex: 9)

        let items = [request, preamble] + tools + [answer, marker, thinking, noop] + toolHeavyFollowUpTurn(base: 100)
        let transcript = AgentTranscriptIO.buildTranscript(from: items, terminalState: .completed, compact: false)
        let turn = try XCTUnwrap(transcript.turns.first)
        XCTAssertEqual(turn.conclusionActivityID, answer.id)

        for replyPresentation in [false, true] {
            let fullProjection = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: transcript,
                turnCaches: [:],
                excludingQuiet: true,
                replyPresentation: replyPresentation
            ).projection
            let turnBlocks = fullProjection.workingBlocks.filter { $0.turnID == turn.id }
            let conclusion = try XCTUnwrap(turnBlocks.first { $0.kind == .conclusion })
            XCTAssertEqual(conclusion.rows.first?.id, answer.id)
            XCTAssertEqual(conclusion.rows.first?.text, "Build 79 is out and notarized.")
            let groupedBlocks = turnBlocks.filter { $0.kind == .groupedHistory }
            XCTAssertFalse(groupedBlocks.isEmpty)
            XCTAssertTrue(groupedBlocks.contains { $0.groupedHistory?.summary.collapsedDisplay?.title == "Ran commands" })
            XCTAssertFalse(groupedBlocks.contains { $0.activityIDs.contains(answer.id) })
            XCTAssertFalse(groupedBlocks.contains { $0.groupedHistory?.summary.toolSummary?.shortNarration == "[rp:noop]" })
        }

        for tier in [AgentTranscriptRetentionTier.condensed, .summary] {
            var seed = transcript
            seed.turns[0].retentionTier = tier
            let compacted = AgentTranscriptCompactor.compact(seed)
            let projection = AgentTranscriptProjectionBuilder.buildWithCaches(
                from: compacted,
                turnCaches: [:],
                excludingQuiet: true,
                replyPresentation: true
            ).projection
            let turnBlocks = projection.workingBlocks.filter { $0.turnID == turn.id }
            let conclusion = try XCTUnwrap(turnBlocks.first { $0.kind == .conclusion })
            XCTAssertEqual(conclusion.rows.first?.text, "Build 79 is out and notarized.")
            XCTAssertFalse(turnBlocks.flatMap(\.rows).contains { $0.text == "[rp:noop]" })
            XCTAssertNotEqual(compacted.turns[0].responseSpans.first?.collapsedSummary?.toolSummary?.shortNarration, "[rp:noop]")
        }
    }

    func testShortAnswerNotDisplacedByDirectUncertifiedNoop() throws {
        let request = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Status?", sequenceIndex: 0)
        let tools = bashPair(base: 1, label: "status")
        let shortAnswer = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 5), kind: .assistant, text: "Build 79 is out", sequenceIndex: 3)
        let noop = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 6), kind: .assistant, text: " [rp:noop]\n", sequenceIndex: 4)

        let transcript = AgentTranscriptIO.buildTranscript(
            from: [request] + tools + [shortAnswer, noop],
            terminalState: .completed,
            compact: false
        )
        let turn = try XCTUnwrap(transcript.turns.first)
        XCTAssertEqual(turn.conclusionActivityID, shortAnswer.id)
    }

    func testCertifiedQuietNoopRetainsAuditWitnessAndHidesLiteralTokenLocally() throws {
        let wakeID = UUID()
        let request = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Ship Build 79", sequenceIndex: 0)
        let tools = bashPair(base: 1, label: "release")
        let answer = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 10), kind: .assistant, text: "Build 79 is out.", sequenceIndex: 3)
        var marker = AgentChatItem(id: wakeID, timestamp: Date(timeIntervalSince1970: 11), kind: .system, text: AgentLaneUpdateDisplayAttribution.canonicalSystemText, sequenceIndex: 4)
        marker.quietCheckInWakeID = wakeID
        var noop = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 12), kind: .assistant, text: "[rp:noop]", sequenceIndex: 5)
        noop.quietCheckInWakeID = wakeID

        let ordinary = AgentTranscriptIO.buildTranscript(from: [request] + tools + [answer], terminalState: .completed, compact: false)
        let baseline = try XCTUnwrap(ordinary.turns.first)
        let items = [request] + tools + [answer, marker, noop] + toolHeavyFollowUpTurn(base: 100)
        let transcript = AgentTranscriptIO.buildTranscript(
            from: items,
            terminalState: .completed,
            compact: false,
            quietLocalBaselines: [
                baseline.id: AgentTranscriptQuietLocalTurn(
                    summary: nil,
                    conclusionActivityID: baseline.conclusionActivityID,
                    completedAt: baseline.completedAt
                )
            ]
        )
        let turn = try XCTUnwrap(transcript.turns.first)
        XCTAssertEqual(turn.conclusionActivityID, noop.id)
        XCTAssertEqual(turn.quietLocal?.conclusionActivityID, answer.id)

        let localProjection = AgentTranscriptProjectionBuilder.buildWithCaches(
            from: transcript,
            turnCaches: [:],
            excludingQuiet: true,
            replyPresentation: true
        ).projection
        let turnBlocks = localProjection.workingBlocks.filter { $0.turnID == turn.id }
        let conclusion = try XCTUnwrap(turnBlocks.first { $0.kind == .conclusion })
        XCTAssertEqual(conclusion.rows.first?.id, answer.id)
        XCTAssertEqual(conclusion.rows.first?.text, "Build 79 is out.")
        XCTAssertFalse((localProjection.workingRows + localProjection.archivedRows).contains { $0.text == "[rp:noop]" })
    }

    func testLaterRealAnswerSupersedesPreservedConclusionAndOrdinaryToolTailStaysNil() throws {
        let request = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), kind: .user, text: "Run", sequenceIndex: 0)
        let first = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 2), kind: .assistant, text: "Build 79 is out.", sequenceIndex: 1)
        let noop = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 3), kind: .assistant, text: "[rp:noop]", sequenceIndex: 2)
        let second = AgentChatItem(id: UUID(), timestamp: Date(timeIntervalSince1970: 4), kind: .assistant, text: "Hotfix 79.1 is out.", sequenceIndex: 3)

        let superseded = AgentTranscriptIO.buildTranscript(
            from: [request, first, noop, second],
            terminalState: .completed,
            compact: false
        )
        XCTAssertEqual(superseded.turns.first?.conclusionActivityID, second.id)

        let toolOnlyTail = AgentTranscriptIO.buildTranscript(
            from: [request, first] + bashPair(base: 2, label: "check"),
            terminalState: .completed,
            compact: false
        )
        XCTAssertNil(toolOnlyTail.turns.first?.conclusionActivityID)
    }

    func testReplyClassifierDoesNotPromoteNoopToken() {
        let activities = [
            AgentTranscriptActivity(id: UUID(), timestamp: Date(timeIntervalSince1970: 1), sequenceIndex: 0, role: .note, itemKind: .user, text: "Hi"),
            AgentTranscriptActivity(id: UUID(), timestamp: Date(timeIntervalSince1970: 2), sequenceIndex: 1, role: .assistant, itemKind: .assistant, text: "Build 79 is out."),
            AgentTranscriptActivity(id: UUID(), timestamp: Date(timeIntervalSince1970: 3), sequenceIndex: 2, role: .assistant, itemKind: .assistant, text: "[rp:noop]")
        ]
        XCTAssertEqual(AgentTranscriptReplyClassifier.replyActivityIDs(in: activities), [activities[1].id])
    }
}
