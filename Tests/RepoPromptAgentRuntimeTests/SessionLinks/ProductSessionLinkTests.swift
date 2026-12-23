import Foundation
import RepoPromptAgentRuntime
import XCTest

final class ProductSessionLinkTests: XCTestCase {
    func testSessionLinksOpenTheProductThatWroteThem() throws {
        let workspaceID = try XCTUnwrap(UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        let sessionID = try XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222"))
        #if MINIBRAIN_AGENT && DEBUG
            let scheme = "minibrain-agent-debug"
        #elseif MINIBRAIN_AGENT
            let scheme = "minibrain-agent"
        #else
            let scheme = "repoprompt-ce"
        #endif

        XCTAssertEqual(
            AgentSessionDeepLink.canonicalSessionURL(workspaceID: workspaceID, sessionID: sessionID)?.absoluteString,
            "\(scheme)://agent/session?workspace_id=\(workspaceID)&session_id=\(sessionID)"
        )
    }

    func testSessionWithoutAWorkspaceHasNoLink() {
        XCTAssertNil(AgentSessionDeepLink.canonicalSessionURL(workspaceID: nil, sessionID: UUID()))
    }
}
