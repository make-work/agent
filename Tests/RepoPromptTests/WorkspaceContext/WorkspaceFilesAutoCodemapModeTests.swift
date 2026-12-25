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

/// A closed window must release its view model and its subscription on the shared store.
/// The observation loop captures the store and re-acquires `self` for each event.
@MainActor
final class WorkspaceFilesViewModelStreamLifetimeTests: XCTestCase {
    private func waitUntil(
        _ condition: @MainActor () async -> Bool,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let satisfied = await condition()
        XCTAssertTrue(satisfied, "Timed out waiting for condition", file: file, line: line)
    }

    func testViewModelDeallocatesAndStoreStreamsEndAfterRelease() async {
        let store = WorkspaceFileContextStore()
        var viewModel: WorkspaceFilesViewModel? =
            WorkspaceFilesViewModel(workspaceFileContextStore: store)
        weak var weakVM = viewModel

        // The subscription registers asynchronously from the observation task.
        await waitUntil {
            await store.appliedIndexContinuationCountForTesting() == 1
        }

        viewModel = nil

        await waitUntil { weakVM == nil }
        await waitUntil {
            await store.appliedIndexContinuationCountForTesting() == 0
        }
    }

    /// Releasing one window's view model must not disturb another window's
    /// subscriptions on the same store.
    func testReleasingOneViewModelKeepsSiblingSubscriptionsAlive() async {
        let store = WorkspaceFileContextStore()
        var closingVM: WorkspaceFilesViewModel? =
            WorkspaceFilesViewModel(workspaceFileContextStore: store)
        let liveVM = WorkspaceFilesViewModel(workspaceFileContextStore: store)
        weak var weakClosing = closingVM
        weak var weakLive = liveVM

        await waitUntil {
            await store.appliedIndexContinuationCountForTesting() == 2
        }

        closingVM = nil

        await waitUntil { weakClosing == nil }
        await waitUntil {
            await store.appliedIndexContinuationCountForTesting() == 1
        }
        XCTAssertNotNil(weakLive)
    }
}
