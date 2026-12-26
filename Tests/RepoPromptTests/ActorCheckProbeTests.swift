import RepoPromptAgentProviderContracts
@testable import RepoPromptApp
import XCTest

/// Only for the test run with actor checks: calls the session actor from the main thread on purpose.
@AgentSessionActor
final class ActorCheckProbeTests: XCTestCase {
    func testRunsOffItsActorOnPurpose() {
        XCTAssertFalse(AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: UUID()))
    }

    func testRunsOnItsActor() async {
        XCTAssertFalse(AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: UUID()))
    }
}
