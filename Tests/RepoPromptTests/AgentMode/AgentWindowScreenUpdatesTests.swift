import AppKit
import Combine
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Counts each store's own redraw signal. While a window is visible the tests don't suspend, so the
/// real display link can't fire and `run()` stands in for one display refresh.
@MainActor
final class AgentWindowScreenUpdatesTests: XCTestCase {
    private struct Fixture {
        let viewModel: AgentModeViewModel
        let workspace: WorkspaceManagerViewModel
        let tabID: UUID
        let endpoint: DomainAgentSessionLinkEndpointIdentity

        @MainActor var ui: AgentModeUIFacades {
            viewModel.ui
        }

        @MainActor var lastRowText: String? {
            ui.transcript.snapshot.presentation.visibleRows.last?.text
        }
    }

    @MainActor
    private final class Redraws {
        private(set) var transcript = 0
        private(set) var statusPills = 0
        private(set) var sidebar = 0
        private(set) var composer = 0
        private(set) var runInteraction = 0
        private var observations: Set<AnyCancellable> = []

        init(_ ui: AgentModeUIFacades) {
            ui.transcript.objectWillChange.sink { [unowned self] in transcript += 1 }.store(in: &observations)
            ui.statusPills.objectWillChange.sink { [unowned self] in statusPills += 1 }.store(in: &observations)
            ui.sessionSidebar.objectWillChange.sink { [unowned self] in sidebar += 1 }.store(in: &observations)
            ui.composer.objectWillChange.sink { [unowned self] in composer += 1 }.store(in: &observations)
            ui.runInteraction.objectWillChange.sink { [unowned self] in runInteraction += 1 }.store(in: &observations)
        }

        var all: [Int] {
            [transcript, statusPills, sidebar, composer, runInteraction]
        }
    }

    private func makeFixture() throws -> Fixture {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 84,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Screen updates")
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        let fixture = try Fixture(
            viewModel: viewModel, workspace: workspace, tabID: tabID,
            endpoint: AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        )
        // Publish the chat once, so the counts below start from a chat that is already on screen.
        viewModel.testAppendMockTranscriptMessage(tabID: tabID, role: .user, text: "Start")
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: without a window the refresh is immediate")
        return fixture
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func changeChatSidebarAndLink(_ fixture: Fixture, times: Int) {
        for index in 1 ... times {
            fixture.viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Message \(index)")
            fixture.ui.sessionSidebar.refresh()
            var pills = fixture.ui.statusPills.snapshot
            pills.keepAlive = .init(endpoint: fixture.endpoint, enabled: true, requiresOversight: false, intervalSeconds: index)
            fixture.ui.statusPills.update(pills)
        }
    }

    func testManyChangesInOneDisplayRefreshRedrawEachStoreOnce() throws {
        let fixture = try makeFixture()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let sidebarRevision = fixture.ui.sessionSidebar.snapshot.rowContentRevision

        changeChatSidebarAndLink(fixture, times: 100)

        XCTAssertEqual(redraws.all, [0, 0, 0, 0, 0])
        XCTAssertEqual(fixture.ui.statusPills.snapshot.keepAlive?.intervalSeconds, 100, "Values don't wait")
        XCTAssertGreaterThanOrEqual(fixture.ui.sessionSidebar.snapshot.rowContentRevision, sidebarRevision + 100)

        updates.run()

        XCTAssertEqual([redraws.transcript, redraws.statusPills, redraws.sidebar], [1, 1, 1])
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
        XCTAssertEqual(fixture.lastRowText, "Message 100")

        let settled = redraws.all
        updates.run()
        XCTAssertEqual(redraws.all, settled, "Nothing is left for the next display refresh")
    }

    func testWithoutAWindowEveryChangeRedrawsAtOnce() throws {
        let fixture = try makeFixture()
        let redraws = Redraws(fixture.ui)

        changeChatSidebarAndLink(fixture, times: 100)

        for count in [redraws.transcript, redraws.statusPills, redraws.sidebar] {
            XCTAssertGreaterThanOrEqual(count, 100)
        }
        XCTAssertEqual(fixture.lastRowText, "Message 100")
    }

    func testReadingRightAfterAnUrgentRefreshCanFinishItFirst() throws {
        let fixture = try makeFixture()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }

        fixture.viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Newest")
        fixture.viewModel.flushPendingUIRefresh()

        XCTAssertEqual(fixture.lastRowText, "Newest")
    }

    func testUserSidebarChangesRedrawAtOnce() throws {
        let fixture = try makeFixture()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)

        fixture.ui.sessionSidebar.toggleGroupCollapsed("Group")
        XCTAssertEqual(redraws.sidebar, 1)
        fixture.ui.sessionSidebar.setSidebarTab(.pinned)
        XCTAssertEqual(redraws.sidebar, 2)
    }

    func testHiddenWindowRedrawsOnceWithTheFinalStreamedText() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)

        // The second round arrives after the first one's 75 ms pace ended with the window still hidden.
        for round in 1 ... 2 {
            for part in 1 ... 20 {
                viewModel.testAppendStreamingAssistantDelta(tabID: fixture.tabID, delta: "\(round).\(part) ", urgentUIRefresh: false)
            }
            if round == 1 {
                XCTAssertNotNil(viewModel.uiRefreshTask, "precondition: streaming asked for a refresh")
                try await AsyncTestWait.waitUntil("the streaming pace ends") { viewModel.uiRefreshTask == nil }
            }
        }
        XCTAssertEqual(redraws.all, [0, 0, 0, 0, 0])
        XCTAssertEqual(fixture.lastRowText, "Start")

        updates.setVisible(true)

        XCTAssertEqual(redraws.transcript, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
        XCTAssertTrue(try XCTUnwrap(fixture.lastRowText).contains("2.20"))
    }

    func testHiddenWindowStillReceivesWorkspaceChangesAndRedrawsWhenShown() async throws {
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let state = try agentDetailScene(in: owner).state
        let ui = state.agentModeViewModel.ui
        let first = ComposeTabState(name: "First"), second = ComposeTabState(name: "Second")
        await seedAgentDetailWorkspace(
            WorkspaceModel(name: "Hidden", repoPaths: [], composeTabs: [first, second], activeComposeTabID: first.id), in: state
        )
        // From here on nothing suspends, so the window can't be sampled again.
        state.setIsPresentationVisible(false)
        ui.screenUpdates.run()
        var publishes = 0
        let observation = state.workspaceManager.objectWillChange.sink { publishes += 1 }
        defer { observation.cancel() }

        let other = WorkspaceModel(name: "Other", repoPaths: [], composeTabs: [second], activeComposeTabID: second.id)
        state.workspaceManager.workspaces.append(other)
        state.workspaceManager.setActiveWorkspaceID(other.id)

        XCTAssertGreaterThan(publishes, 0)
        XCTAssertEqual(state.workspaceManager.activeWorkspaceID, other.id)

        let redraws = Redraws(ui)
        ui.sessionSidebar.refresh()
        XCTAssertEqual(redraws.sidebar, 0)

        state.setIsPresentationVisible(true)
        XCTAssertEqual(redraws.sidebar, 1)
    }

    func testClosingTheWindowStopsWaiting() throws {
        let owner = WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let state = try agentDetailScene(in: owner).state
        let ui = state.agentModeViewModel.ui
        state.setIsPresentationVisible(false)
        ui.screenUpdates.run()
        let redraws = Redraws(ui)
        ui.sessionSidebar.refresh()
        XCTAssertEqual(redraws.sidebar, 0)

        state.beginClose()
        let afterClose = redraws.sidebar
        XCTAssertGreaterThanOrEqual(afterClose, 1)
        ui.sessionSidebar.refresh()
        XCTAssertEqual(redraws.sidebar, afterClose + 1)
    }
}
