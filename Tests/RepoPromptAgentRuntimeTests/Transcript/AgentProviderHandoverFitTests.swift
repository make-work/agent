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
            XCTAssertLessThan(text.utf8.count + input + late, Handover.antigravityMaximumPromptBytes)
        }
        // A message that fills the prompt by itself still goes, without any history.
        XCTAssertNil(try fit(turns, agent: .antigravity, input: String(repeating: "i", count: 180_000)))
        XCTAssertNil(try fit(turns, agent: .codexExec, input: String(repeating: "i", count: Handover.codexMaximumInputScalars)))
    }

    func testSmallWindowCarriesLess() throws {
        let turns = (0 ..< 500).map { turn($0) }
        let small = try XCTUnwrap(fit(turns, window: 90000)), large = try XCTUnwrap(fit(turns))
        XCTAssertLessThan(small.utf8.count, large.utf8.count)
        XCTAssertTrue(small.contains("turn-499-"))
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
