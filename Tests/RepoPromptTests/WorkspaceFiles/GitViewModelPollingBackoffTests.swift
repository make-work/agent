@testable import RepoPromptApp
import RepoPromptVCS
import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class GitViewModelPollingBackoffTests: XCTestCase {
    private let base: UInt64 = 2_500_000_000

    func testUnchangedResultsBackOffToBoundAndChangeRestoresBase() async throws {
        let model = GitViewModel()
        let root = makeRoot("one")
        model.updateRootFolders([root])
        let detection = GitStatusActor.RepoDetection(
            rootPath: root.fullPath, isGitRepo: false, backendKind: nil, gitWorktreeContext: nil
        )
        for expected in [base, 5_000_000_000, 10_000_000_000, 20_000_000_000, 30_000_000_000, 30_000_000_000] {
            let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
            finish([detection], true)
            XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, expected)
        }
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        finish([.init(rootPath: root.fullPath, isGitRepo: true, backendKind: nil, gitWorktreeContext: nil)], true)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testRootChangeResetsWithoutOldCompletionUndoingIt() async throws {
        let model = GitViewModel()
        let first = makeRoot("one")
        let second = makeRoot("two")
        model.updateRootFolders([first])
        for _ in 0 ..< 5 {
            let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
            finish([], true)
        }
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, 30_000_000_000)
        let oldFinish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        model.updateRootFolders([second])
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        oldFinish([], true)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        await model.shutdownForWindowClose()
    }

    func testCancelledRefreshDoesNotAdvanceDelayAndWindowCloseJoinsLoop() async throws {
        let model = GitViewModel()
        model.updateRootFolders([makeRoot("one")])
        let finish = try XCTUnwrap(model.test_beginPeriodicGitContextRefresh())
        XCTAssertNil(model.test_beginPeriodicGitContextRefresh(), "Refreshes must not overlap")
        finish([], false)
        XCTAssertEqual(model.test_gitContextRefreshDelayNanoseconds, base)
        XCTAssertTrue(model.test_hasGitContextRefreshTask)
        await model.shutdownForWindowClose()
        XCTAssertFalse(model.test_hasGitContextRefreshTask)
        XCTAssertEqual(model.test_pendingWindowCloseTaskCount, 0)
    }

    private func makeRoot(_ name: String) -> WorkspaceRootRecord {
        // Model-only roots: no scratch directories or Git repositories are created.
        WorkspaceRootRecord(name: name, fullPath: "/nonexistent/item4-polling/" + name)
    }
}
