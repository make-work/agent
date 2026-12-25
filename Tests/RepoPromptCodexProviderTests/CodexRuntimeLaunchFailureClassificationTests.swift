import Foundation
import RepoPromptCodexProvider
import RepoPromptShared
import XCTest

final class CodexRuntimeLaunchFailureClassificationTests: XCTestCase {
    func testSentinelClassifierAcceptsPrefixedMessagesAndRejectsRewrittenGuidance() throws {
        let name = MCPFilesystemIdentity.current.product == .repoPromptCE ? "RepoPrompt" : MCPFilesystemIdentity.current.productDisplayName
        let failure = try XCTUnwrap(CodexRuntimeAuthority.Failure.bundledResourcesUnavailable.errorDescription)
        XCTAssertTrue(failure.hasPrefix("\(name) could not start Codex:"), failure)
        XCTAssertTrue(CodexProviderHelpers.isCodexExecutableUnavailableMessage(failure))
        XCTAssertTrue(CodexProviderHelpers.isCodexExecutableUnavailableMessage("\n  \(failure)"), "Leading whitespace is tolerated")
        XCTAssertFalse(
            CodexProviderHelpers.isCodexExecutableUnavailableMessage(
                "The selected Codex runtime could not be started. Reinstall RepoPrompt CE or configure a valid explicit override."
            )
        )
        XCTAssertFalse(
            CodexProviderHelpers.isCodexExecutableUnavailableMessage(
                "Permission denied. Ensure the 'codex' executable is accessible."
            )
        )
        XCTAssertFalse(
            CodexProviderHelpers.isCodexExecutableUnavailableMessage(
                "Codex is unavailable because \(failure)"
            )
        )
    }
}
