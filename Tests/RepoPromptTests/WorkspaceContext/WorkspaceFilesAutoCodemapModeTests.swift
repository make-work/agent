@testable import RepoPromptApp
@testable import RepoPromptWorkspaceContext
import XCTest

@MainActor
final class WorkspaceFilesAutoCodemapModeTests: XCTestCase {
    func testSavedCodeMapPathsSurviveWindowRoundTripUntilCleared() async {
        let viewModel = WorkspaceFilesViewModel()
        let saved = StoredSelection(manualCodemapPaths: ["/missing/Saved.swift"], codemapAutoEnabled: false)

        await viewModel.applyStoredSelection(saved)

        XCTAssertTrue(viewModel.selectedFiles.isEmpty)
        XCTAssertEqual(viewModel.snapshotSelection(), saved)

        await viewModel.clearSelection()
        XCTAssertTrue(viewModel.snapshotSelection().manualCodemapPaths.isEmpty)
    }
}

/// Without a main-actor TREE projection, `WorkspaceFilesViewModel` holds no per-window
/// `appliedIndexEvents` stream subscription and deallocates cleanly when closed.
@MainActor
final class WorkspaceFilesViewModelStreamLifetimeTests: XCTestCase {
    func testViewModelDeallocatesWithoutOpeningAppliedIndexStreams() async {
        let store = WorkspaceFileContextStore()
        var viewModel: WorkspaceFilesViewModel? =
            WorkspaceFilesViewModel(workspaceFileContextStore: store)
        weak var weakVM = viewModel

        let countWhileLive = await store.appliedIndexContinuationCountForTesting()
        XCTAssertEqual(countWhileLive, 0)

        viewModel = nil
        XCTAssertNil(weakVM)

        let countAfterRelease = await store.appliedIndexContinuationCountForTesting()
        XCTAssertEqual(countAfterRelease, 0)
    }

    func testReleasingOneViewModelKeepsSiblingAlive() async {
        let store = WorkspaceFileContextStore()
        var closingVM: WorkspaceFilesViewModel? =
            WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let liveVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        weak var weakClosing = closingVM
        weak var weakLive = liveVM

        closingVM = nil
        XCTAssertNil(weakClosing)
        XCTAssertNotNil(weakLive)

        let count = await store.appliedIndexContinuationCountForTesting()
        XCTAssertEqual(count, 0)
    }
}
