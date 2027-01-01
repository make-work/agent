import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import XCTest

final class AgentTabSessionWaitStatusTests: XCTestCase {
    @AgentSessionActor
    func testWaitTextWinsOverProviderTextAndGivesItBack() async {
        let session = AgentTabSession(tabID: UUID(), reconcileContextWindow: { _ in })
        let first = UUID(), second = UUID()
        session.beginWaitStatus(AgentWaitText.agents(1), id: first)
        XCTAssertEqual(session.shownStatusText, "Waiting for another agent…")
        session.runningStatusText = "Thinking…"
        XCTAssertEqual(session.shownStatusText, "Waiting for another agent…")
        session.endWaitStatus(first)
        XCTAssertEqual(session.shownStatusText, "Thinking…")

        session.beginWaitStatus(AgentWaitText.agents(1), id: first)
        session.beginWaitStatus(AgentWaitText.agents(2), id: second)
        XCTAssertEqual(session.shownStatusText, "Waiting for 2 agents…")
        session.endWaitStatus(first)
        XCTAssertEqual(session.shownStatusText, "Waiting for 2 agents…")
        session.endWaitStatus(second)
        XCTAssertEqual(session.shownStatusText, "Thinking…")
    }
}
