import Foundation
@testable import RepoPromptMCPCore
import XCTest

final class MCPBackendSelectionTests: XCTestCase {
    func testAppBackendIsAcceptedCaseInsensitively() {
        XCTAssertEqual(MCPBackendSelection.parse("app"), .success(.app))
        XCTAssertEqual(MCPBackendSelection.parse("APP"), .success(.app))
    }

    func testHeadlessBackendReturnsExplicitRemovalError() {
        for raw in ["headless", "HEADLESS"] {
            let result = MCPBackendSelection.parse(raw)
            XCTAssertEqual(result, .failure(.headlessRemoved))
            if case let .failure(error) = result {
                XCTAssertTrue(error.cliMessage.contains("--backend headless"), error.cliMessage)
                XCTAssertTrue(error.cliMessage.contains("--backend app"), error.cliMessage)
            }
        }
    }

    func testOtherBackendValuesAreRejected() {
        for raw in ["", "auto", "direct", "stdio"] {
            XCTAssertEqual(MCPBackendSelection.parse(raw), .failure(.invalidValue(raw)))
        }
    }
}
