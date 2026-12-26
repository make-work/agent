import Foundation
import RepoPromptAgentRuntime
import XCTest

final class AgentSessionLinkSubagentCensusTests: XCTestCase {
    private typealias Census = AgentSessionLinkSubagentCensus

    func testDetailUpdateMatchesARebuildAndReportsAChildItCannotPlace() {
        let parent = UUID()
        let start = Date(timeIntervalSince1970: 1000)
        var saved = (0 ..< 300).map { index in
            Census.Record(
                sessionID: UUID(), parentSessionID: parent, isLiveInFlight: false,
                name: "Child \(index)", lastActivityAt: start.addingTimeInterval(Double(index))
            )
        }
        var live = Census.Record(
            sessionID: UUID(), parentSessionID: parent, isLiveInFlight: true, name: "Live", lastActivityAt: start
        )
        var census = Census(persisted: [], index: saved, live: [live])

        saved[299].name = "Renamed"
        saved[299].lastActivityAt = start.addingTimeInterval(-1)
        XCTAssertTrue(census.updateDetails(
            for: saved[299].sessionID, parent: parent, name: "Renamed", activity: saved[299].lastActivityAt
        ))
        XCTAssertEqual(census, Census(persisted: [], index: saved, live: [live]))
        XCTAssertEqual(census.childrenByParent[parent]?.first?.sessionID, saved[299].sessionID)

        // A running child is found under its live parent even when the saved row names another.
        live.name = "Live renamed"
        XCTAssertTrue(census.updateDetails(for: live.sessionID, parent: UUID(), name: "Live renamed", activity: start))
        XCTAssertEqual(census, Census(persisted: [], index: saved, live: [live]))

        XCTAssertTrue(census.updateDetails(for: UUID(), parent: nil, name: "No parent", activity: start))
        XCTAssertFalse(census.updateDetails(for: UUID(), parent: parent, name: "Unknown child", activity: start))
        XCTAssertEqual(census, Census(persisted: [], index: saved, live: [live]))
    }
}
