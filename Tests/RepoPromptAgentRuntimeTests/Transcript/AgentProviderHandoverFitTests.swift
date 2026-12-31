import Foundation
@testable import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import XCTest

final class AgentProviderHandoverFitTests: XCTestCase {
    private typealias Handover = AgentProviderHandover

    private func turn(_ index: Int, bytes: Int = 1000, settled: Bool = true) -> AgentTranscriptTurn {
        let request = AgentChatItem.user("turn-\(index)-" + String(repeating: "h", count: bytes), sequenceIndex: index)
        return AgentTranscriptTurn(
            request: .init(from: request), responseSpans: [], conclusionActivityID: nil,
            terminalState: settled ? .completed : nil, startedAt: request.timestamp,
            completedAt: settled ? request.timestamp : nil
        )
    }

    private func fit(
        _ turns: [AgentTranscriptTurn], firstTurn: Int = 0, agent: AgentProviderKind = .claudeCode,
        window: Int? = 1_000_000, input: String = "go", reference: Handover.HistoryReference? = nil
    ) throws -> String? {
        try Handover.fitted(
            Handover.project(AgentTranscript(turns: turns)), firstTurn: firstTurn,
            source: .init(provider: "source", model: "model"), historyReference: reference,
            allowance: .init(agent: agent, window: window, instructions: ["system"], parkedNote: nil, composedInput: input)
        )
    }

    func testReferenceNamesEveryTurnAndCarriesNone() throws {
        let source = try Handover.Source(provider: "source", model: "model")
        let history = try Handover.HistoryReference(server: "RepoPrompt", sessionID: UUID(), historyAllowed: true, indicesMatch: true)
        let projection = try Handover.project(AgentTranscript(turns: (0 ..< 500).map { turn($0) }))
        for (reference, availability) in [(history, "readable"), (nil, "not_in_handover")] {
            let text = try XCTUnwrap(Handover.reference(to: projection, source: source, historyReference: reference))
            XCTAssertTrue(text.contains("mode=\"newest_turns\""))
            XCTAssertTrue(text.contains("availability=\"\(availability)\" first=\"0\" last=\"499\""), text)
            XCTAssertFalse(text.contains("<turn "))
            XCTAssertLessThan(text.utf8.count, 2048)
        }
        XCTAssertNil(try Handover.reference(to: Handover.project(.empty), source: source, historyReference: history))
    }

    func testShortChatIsCarriedWhole() throws {
        let text = try XCTUnwrap(fit((0 ..< 3).map { turn($0) }))
        XCTAssertTrue(text.contains("mode=\"history\""))
        XCTAssertFalse(text.contains("older_turns"))
        XCTAssertTrue(text.contains("turn-0-") && text.contains("turn-2-"))
    }

    func testLongChatKeepsTheNewestWholeTurnsWithinTheTarget() throws {
        let reference = try Handover.HistoryReference(server: "RepoPrompt", sessionID: UUID(), historyAllowed: true, indicesMatch: true)
        let text = try XCTUnwrap(fit((0 ..< 500).map { turn($0) }, reference: reference))
        let kept = (0 ..< 500).filter { text.contains("turn-\($0)-") }
        XCTAssertEqual(kept, Array(kept[0] ... 499), "Turns are never skipped")
        XCTAssertLessThanOrEqual(text.utf8.count, Handover.SendAllowance.targetBytes)
        XCTAssertGreaterThan(text.utf8.count, Handover.SendAllowance.targetBytes - 4000, "The room is used")
        XCTAssertTrue(text.contains("availability=\"readable\" first=\"0\" last=\"\(kept[0] - 1)\""))
    }

    func testOversizedNewestTurnLeavesOnlyTheReference() throws {
        let text = try XCTUnwrap(fit([turn(0), turn(1, bytes: 200_000)]))
        XCTAssertFalse(text.contains("<turn "))
        XCTAssertTrue(text.contains("first=\"0\" last=\"1\""))
    }

    func testUnfinishedLastTurnIsCarried() throws {
        XCTAssertTrue(try XCTUnwrap(fit([turn(0), turn(1, settled: false)])).contains("turn-1-"))
    }

    func testTurnsASavedHandoverLeftOutStayOut() throws {
        let text = try XCTUnwrap(fit((0 ..< 5).map { turn($0) }, firstTurn: 3))
        XCTAssertFalse(text.contains("turn-2-"))
        XCTAssertTrue(text.contains("turn-3-") && text.contains("turn-4-"))
        XCTAssertFalse(try XCTUnwrap(fit((0 ..< 5).map { turn($0) }, firstTurn: .max)).contains("<turn "))
    }

    func testProviderLimitsHoldWithTheLargestLateText() throws {
        let turns = (0 ..< 500).map { turn($0) }
        for input in [2, 40000] {
            let text = try XCTUnwrap(fit(turns, agent: .antigravity, input: String(repeating: "i", count: input)))
            let late = AgentSessionLinkPrompts.maximumOverseerMessageRenderedBytes + AgentSessionLinkPromptBudgets.maximumRenderedBytes
            XCTAssertLessThan(text.utf8.count + input + late + 256, Handover.antigravityMaximumPromptBytes)
        }
        // A message that fills the prompt by itself still goes, without any history.
        XCTAssertNil(try fit(turns, agent: .antigravity, input: String(repeating: "i", count: 180_000)))
        XCTAssertNil(try fit(turns, agent: .codexExec, input: String(repeating: "i", count: Handover.codexMaximumInputScalars)))
    }

    func testAMessageThatFillsTheLimitLeavesNoRoomForANote() {
        func allowance(_ input: Int, _ agent: AgentProviderKind) -> Handover.SendAllowance {
            .init(agent: agent, window: nil, instructions: ["system"], parkedNote: nil, composedInput: String(repeating: "i", count: input))
        }
        XCTAssertTrue(allowance(40000, .antigravity).hasRoom)
        XCTAssertFalse(allowance(180_000, .antigravity).hasRoom)
        XCTAssertFalse(allowance(Handover.codexMaximumInputScalars, .codexExec).hasRoom)
        XCTAssertTrue(allowance(Handover.codexMaximumInputScalars, .claudeCode).hasRoom, "No fixed limit applies")
    }

    func testSavedReferenceFollowsTheChatItIsSentFrom() throws {
        let projection = try Handover.project(AgentTranscript(turns: (0 ..< 3).map { turn($0) }))
        func reference() throws -> Handover.HistoryReference? {
            try .init(server: "RepoPrompt", sessionID: UUID(), historyAllowed: true, indicesMatch: true)
        }
        let old = try XCTUnwrap(reference()), current = try XCTUnwrap(reference())
        /// A summary kept by an earlier version. Its own words look like a reference and must stay as they are.
        func summary(of projection: Handover.Projection, _ reference: Handover.HistoryReference?) throws -> String {
            try XCTUnwrap(Handover.reference(to: projection, source: .init(provider: "a", model: "b"), historyReference: reference))
                .replacing("mode=\"newest_turns\"", with: "mode=\"summary\"")
                .replacing("\n</repoprompt", with: "\n<summary>availability=\"readable\" &lt;kept></summary>\n</repoprompt")
        }
        let saved = try summary(of: projection, old)
        XCTAssertEqual(Handover.updatingReference(in: saved, projection: projection, historyReference: old), saved)
        XCTAssertEqual(Handover.updatingReference(in: saved, projection: projection, historyReference: current), try summary(of: projection, current))
        XCTAssertEqual(Handover.updatingReference(in: saved, projection: projection, historyReference: nil), try summary(of: projection, nil))
        let shorter = try Handover.project(AgentTranscript(turns: [turn(0)]))
        XCTAssertEqual(
            Handover.updatingReference(in: saved, projection: shorter, historyReference: current), try summary(of: projection, nil),
            "Turns this chat does not have cannot be read"
        )
    }

    func testSmallWindowCarriesLess() throws {
        let turns = (0 ..< 500).map { turn($0) }
        let small = try XCTUnwrap(fit(turns, window: 90000)), large = try XCTUnwrap(fit(turns))
        XCTAssertLessThan(small.utf8.count, large.utf8.count)
        XCTAssertTrue(small.contains("turn-499-"))
    }

    func testAWindowFilledByOtherInputCarriesNothing() throws {
        XCTAssertNil(try fit([turn(0)], window: 20000), "The history reference needs room too")
        let allowance = Handover.SendAllowance(agent: .claudeCode, window: 20000, instructions: ["system"], parkedNote: nil, composedInput: "go")
        XCTAssertTrue(allowance.hasRoom, "A window estimate never drops the warning about an undelivered message")
    }

    func testOnlyAnUnansweredLastRequestIsReportedAsUndelivered() throws {
        XCTAssertTrue(try Handover.project(AgentTranscript(turns: [turn(0)])).endsUnanswered)
        let items: [AgentChatItem] = [.user("asked", sequenceIndex: 0), .assistant("answered", sequenceIndex: 1)]
        let answered = AgentTranscriptIO.rebuiltTranscriptPreservingCompactedPrefix(
            existingTranscript: .empty, workingItems: items, terminalState: .completed, nextSequenceIndex: 2, policy: .canonical
        )
        XCTAssertFalse(try Handover.project(answered).endsUnanswered)
    }
}
