import AppKit
import Combine
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import XCTest

/// Counts each store's own redraw signal. While a window is visible the tests don't suspend, so the
/// real display link can't fire: `run()` stands in for one display refresh, and `finishRebuild` for
/// the background transcript rebuild that a change starts.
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
        private(set) var runtimeMetrics = 0
        private var observations: Set<AnyCancellable> = []

        init(_ ui: AgentModeUIFacades) {
            ui.transcript.objectWillChange.sink { [unowned self] in transcript += 1 }.store(in: &observations)
            ui.statusPills.objectWillChange.sink { [unowned self] in statusPills += 1 }.store(in: &observations)
            ui.sessionSidebar.objectWillChange.sink { [unowned self] in sidebar += 1 }.store(in: &observations)
            ui.composer.objectWillChange.sink { [unowned self] in composer += 1 }.store(in: &observations)
            ui.runInteraction.objectWillChange.sink { [unowned self] in runInteraction += 1 }.store(in: &observations)
            ui.runtimeMetrics.runtimeVM.objectWillChange.sink { [unowned self] in runtimeMetrics += 1 }.store(in: &observations)
        }

        var all: [Int] {
            [transcript, statusPills, sidebar, composer, runInteraction, runtimeMetrics]
        }

        var total: Int {
            all.reduce(0, +)
        }
    }

    private func makeFixture(
        claudeController: any NativeAgentRuntimeControlling = CompactRecordingNativeController()
    ) throws -> Fixture {
        let tabID = UUID()
        let viewModel = AgentModeViewModel(
            testWindowID: 84,
            testWorkspacePath: FileManager.default.currentDirectoryPath,
            codexControllerFactory: { _, _, _, _, _, _ in
                LifecycleNoopCodexController(recorder: LifecycleRecorder())
            },
            claudeControllerFactory: { _, _, _, _ in claudeController },
            connectionPolicyInstaller: { _, _, _, _, _, _, _, _, _, _, _, _, _ in },
            mcpServerEnabler: { true }
        )
        // As in the app, new rows are rebuilt in the background instead of inside each change.
        viewModel.test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = true
        let workspace = AgentSessionLinkEndpointTestSupport.installWorkspace(on: viewModel, tabID: tabID, name: "Screen updates")
        try loadChat(tabID: tabID, in: viewModel)
        let fixture = try Fixture(
            viewModel: viewModel, workspace: workspace, tabID: tabID,
            endpoint: AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        )
        // Publish the chat once, so the counts below start from a chat that is already on screen.
        viewModel.testAppendMockTranscriptMessage(tabID: tabID, role: .user, text: "Start")
        finishRebuild(of: tabID, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: without a window finished rows are shown at once")
        return fixture
    }

    private func finishRebuild(of tabID: UUID, in viewModel: AgentModeViewModel, publishes: Bool = true) {
        viewModel.refreshDerivedTranscriptState(
            for: viewModel.session(for: tabID), reason: .liveMutation, publishActivePresentation: publishes
        )
    }

    private func loadChat(tabID: UUID, in viewModel: AgentModeViewModel) throws {
        let session = viewModel.session(for: tabID)
        session.selectedAgent = .claudeCode
        session.hasLoadedPersistedState = true
        _ = try XCTUnwrap(viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        ))
        session.recordRestorationAuthoritative(.persistedPayloadApplied)
        session.markCurrentBindingHydrated()
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func changeChatSidebarAndLink(_ fixture: Fixture, times: Int, afterEach: () -> Void = {}) {
        for index in 1 ... times {
            fixture.viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Message \(index)")
            fixture.ui.sessionSidebar.refresh()
            var pills = fixture.ui.statusPills.snapshot
            pills.keepAlive = .init(endpoint: fixture.endpoint, enabled: true, requiresOversight: false, intervalSeconds: index)
            fixture.ui.statusPills.update(pills)
            afterEach()
        }
    }

    func testChatOfAClosedWindowStillRebuildsInTheBackground() async {
        weak var closed: AgentModeViewModel?
        let (host, session) = { () -> (AgentSessionRuntimeHost, AgentTabSession) in
            let viewModel = AgentModeViewModel(
                testWindowID: 84,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            closed = viewModel
            return (viewModel.runtimeHost, viewModel.session(for: UUID()))
        }()
        defer { withExtendedLifetime(host) {} }
        XCTAssertNil(closed, "precondition: only the host keeps the chat")

        session.appendItem(.user("Question"))
        XCTAssertNotNil(session.derivedTranscriptRefreshTask, "The rebuild is scheduled, not done on the main thread")
        XCTAssertTrue(session.transcript.turns.isEmpty)
        session.derivedTranscriptRefreshTask?.cancel()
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

        finishRebuild(of: fixture.tabID, in: fixture.viewModel)

        XCTAssertEqual(redraws.total, 0)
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

    func testWithoutAWindowEveryChangeRedrawsAtOnce() async throws {
        let fixture = try makeFixture()
        let redraws = Redraws(fixture.ui)

        changeChatSidebarAndLink(fixture, times: 100) { finishRebuild(of: fixture.tabID, in: fixture.viewModel) }

        for count in [redraws.transcript, redraws.statusPills, redraws.sidebar] {
            XCTAssertGreaterThanOrEqual(count, 100)
        }
        XCTAssertEqual(fixture.lastRowText, "Message 100")

        fixture.viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Last")
        await fixture.viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(fixture.lastRowText, "Last", "The background rebuild shows its rows without another change")
    }

    func testReadingRightAfterAnUrgentRefreshCanFinishItFirst() throws {
        let fixture = try makeFixture()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }

        fixture.viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Newest")
        finishRebuild(of: fixture.tabID, in: fixture.viewModel, publishes: false)
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: the refresh waits for the display")
        fixture.viewModel.flushPendingUIRefresh()

        XCTAssertEqual(fixture.lastRowText, "Newest")
    }

    func testSwitchingChatsWhileARefreshWaitsShowsOnlyTheNewChat() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let other = ComposeTabState(name: "Other")
        var workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
        workspace.composeTabs.append(other)
        fixture.workspace.workspaces = [workspace]
        try loadChat(tabID: other.id, in: viewModel)
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.run()
        let redraws = Redraws(fixture.ui)

        viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Old chat")
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: the old chat's refresh is waiting")
        viewModel.test_setCurrentTabIDOverride(other.id)
        viewModel.testAppendMockTranscriptMessage(tabID: other.id, role: .user, text: "New chat")

        XCTAssertEqual(fixture.ui.transcript.snapshot.currentTabID, other.id, "Which chat is shown can't wait")
        finishRebuild(of: other.id, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "New chat")
        finishRebuild(of: fixture.tabID, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "New chat", "A late rebuild of the old chat isn't shown")
        updates.run()
        XCTAssertEqual(fixture.ui.transcript.snapshot.currentTabID, other.id)
        XCTAssertEqual(fixture.lastRowText, "New chat")
        XCTAssertEqual(redraws.transcript, 1)
    }

    /// Nothing suspends here, so the scheduled rebuild can't start before `finishRebuild` replaces it.
    func testOwnMessageIsShownBeforeItsRebuildAndDrawnOnce() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let session = viewModel.session(for: fixture.tabID)
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.run()
        let redraws = Redraws(fixture.ui)

        viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Mine")
        updates.run()

        XCTAssertNotNil(session.derivedTranscriptRefreshTask, "precondition: the rebuild has not ended")
        XCTAssertEqual(session.transcript.turns.count, 1, "precondition: the rebuild has not ended")
        XCTAssertEqual(fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text), ["Start", "Mine"])
        XCTAssertEqual(
            fixture.ui.transcript.snapshot.presentation.metadata.latestUserMessageID, session.items.last?.id,
            "The view scrolls to the message"
        )
        XCTAssertEqual(redraws.transcript, 1)

        finishRebuild(of: fixture.tabID, in: viewModel)
        updates.run()
        XCTAssertEqual(session.transcript.turns.count, 2)
        XCTAssertEqual(fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text), ["Start", "Mine"])
        XCTAssertEqual(redraws.transcript, 1, "The finished rebuild changes nothing on screen")
    }

    func testSwitchingChatsBeforeARebuildEndsKeepsEachMessageInItsChat() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let other = ComposeTabState(name: "Other")
        var workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
        workspace.composeTabs.append(other)
        fixture.workspace.workspaces = [workspace]
        try loadChat(tabID: other.id, in: viewModel)
        func shownRows() -> [String] {
            fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text)
        }

        viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Mine")
        XCTAssertEqual(viewModel.session(for: fixture.tabID).transcript.turns.count, 1, "precondition: the rebuild has not ended")
        viewModel.test_setCurrentTabIDOverride(other.id)
        viewModel.testAppendMockTranscriptMessage(tabID: other.id, role: .user, text: "Theirs")
        XCTAssertEqual(shownRows(), ["Theirs"])

        finishRebuild(of: fixture.tabID, in: viewModel)
        XCTAssertEqual(shownRows(), ["Theirs"])

        viewModel.test_setCurrentTabIDOverride(fixture.tabID)
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
        XCTAssertEqual(shownRows(), ["Start", "Mine"])
    }

    func testTwoAnswerEditsBeforeARedrawKeepBothAndRedrawOnce() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let session = viewModel.session(for: fixture.tabID)
        let command = try XCTUnwrap(viewModel.runtimeCommand(sessionID: fixture.endpoint.sessionID))
        let runtime = viewModel.interactionRuntime
        let question = AgentAskUserInteraction(questions: [
            AgentAskUserQuestion(
                id: "q", question: "Which?", options: [.init(label: "Test"), .init(label: "Review")], allowsMultiple: true
            )
        ])
        let asking = Task { try await runtime.askUser(command: command, interaction: question) }
        defer { asking.cancel() }
        try await AsyncTestWait.waitUntil("the question is shown") {
            fixture.ui.runInteraction.snapshot.pendingAskUser?.id == question.id
        }
        // From here on nothing suspends until the answers have been checked.
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.run()
        let redraws = Redraws(fixture.ui)

        for label in ["Test", "Review"] {
            var draft = try XCTUnwrap(session.pendingAskUser?.draftsByQuestionID["q"])
            draft.selectedOptionLabels.append(label)
            XCTAssertTrue(runtime.updateAskUserDraft(
                command: command, interactionID: question.id, questionID: "q", draft: draft
            ))
        }

        XCTAssertEqual(redraws.runInteraction, 0)
        XCTAssertEqual(
            fixture.ui.runInteraction.snapshot.pendingAskUser?.draftsByQuestionID["q"]?.selectedOptionLabels, ["Test", "Review"]
        )
        updates.run()
        XCTAssertEqual(redraws.runInteraction, 1)

        XCTAssertTrue(try runtime.resolveAskUserResponse(command: command, interactionID: question.id, skipAll: false))
        let response = try await asking.value
        XCTAssertEqual(response.answersByQuestionID["q"]?.answers, ["Test", "Review"])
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
        fixture.ui.sessionSidebar.setThreadCollapsed(true, for: .tab(fixture.tabID))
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

        // The second round arrives after the first one's wait ended with the window still hidden.
        for round in 1 ... 2 {
            for part in 1 ... 20 {
                viewModel.testAppendStreamingAssistantDelta(tabID: fixture.tabID, delta: "\(round).\(part) ", urgentUIRefresh: false)
            }
            if round == 1 {
                XCTAssertNotNil(viewModel.uiRefreshTask, "precondition: streaming asked for a refresh")
                try await AsyncTestWait.waitUntil("the streaming wait ends") { viewModel.uiRefreshTask == nil }
            }
        }
        await viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(redraws.total, 0)

        updates.setVisible(true)

        XCTAssertEqual(redraws.transcript, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
        XCTAssertTrue(try XCTUnwrap(fixture.lastRowText).contains("2.20"))
    }

    func testSidebarRowsAreComparedOnceAndReadersStillGetCurrentRows() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        // The sidebar has no rows until the window has taken over its workspace's chat list.
        let workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
        viewModel.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
        viewModel.syncTranscriptUIState()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let before = fixture.ui.sessionSidebar.snapshot.rowContentRevision

        for _ in 1 ... 100 {
            viewModel.mcpControlledTabIDs.insert(UUID())
        }
        XCTAssertEqual(fixture.ui.sessionSidebar.snapshot.rowContentRevision, before)
        updates.run()
        XCTAssertEqual(fixture.ui.sessionSidebar.snapshot.rowContentRevision, before + 1)

        viewModel.mcpControlledTabIDs.insert(fixture.tabID)
        let tabs = try XCTUnwrap(fixture.workspace.activeWorkspace?.composeTabs)
        let row = try XCTUnwrap(viewModel.sidebarSessions(for: tabs).first { $0.tabID == fixture.tabID })
        XCTAssertTrue(row.isMCPControlled, "A reader outside the views doesn't wait for the display")
    }

    func testDrawingTheSidebarDoesNotPublishAWaitingComparison() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let tabs = try XCTUnwrap(fixture.workspace.activeWorkspace?.composeTabs)
        viewModel.mcpControlledTabIDs.insert(UUID())
        let drawn = fixture.ui.sessionSidebar.snapshot

        _ = viewModel.sidebarCollapseAllState(for: tabs, currentTabID: fixture.tabID, searchText: "")
        _ = viewModel.collapsibleSidebarThreadKeys(for: tabs, currentTabID: fixture.tabID, searchText: "")
        _ = viewModel.sidebarListProjection(
            workspaceID: fixture.endpoint.workspaceID, composeTabs: tabs, stashedTabs: [], currentTabID: fixture.tabID,
            sidebarSnapshot: drawn, archivedSessionsExpanded: false, showComposeTabsWithoutAgentSessions: true
        )

        XCTAssertEqual(fixture.ui.sessionSidebar.snapshot, drawn)
        updates.run()
        XCTAssertEqual(fixture.ui.sessionSidebar.snapshot.rowContentRevision, drawn.rowContentRevision + 1)
    }

    func testRowsRebuiltWhileTextStreamsWaitUntilTheWindowComesToTheFrontOrTheTurnEnds() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let session = viewModel.session(for: fixture.tabID)
        session.runState = .running
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
        updates.run()
        let redraws = Redraws(fixture.ui)

        func rebuild(with text: String) {
            session.appendItem(.assistant(text, sequenceIndex: session.nextSequenceIndex))
            finishRebuild(of: fixture.tabID, in: viewModel, publishes: false)
            viewModel.runtimeSessionStore.presentation.derivedTranscriptChanged(session)
        }

        rebuild(with: "First")
        rebuild(with: "Second")
        updates.run()
        XCTAssertEqual(redraws.transcript, 0, "A display refresh alone doesn't draw streamed text")

        updates.showLatest()
        XCTAssertEqual(redraws.transcript, 1)
        XCTAssertEqual(fixture.lastRowText, "Second")

        session.runState = .completed
        rebuild(with: "Final")
        updates.run()
        XCTAssertEqual(fixture.lastRowText, "Final", "The last rows of a turn don't wait")
    }

    func testRefreshingNowCancelsAnOlderTimer() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        viewModel.testAppendStreamingAssistantDelta(tabID: fixture.tabID, delta: "Streaming", urgentUIRefresh: false)
        let timer = try XCTUnwrap(viewModel.uiRefreshTask, "precondition: streaming asked for a refresh")

        viewModel.flushPendingUIRefresh()

        XCTAssertTrue(timer.isCancelled, "It would refresh the next text early")
        XCTAssertNil(viewModel.uiRefreshTask)
    }

    // MARK: - What other code reads and does while the window is hidden

    func testNarrowRefreshInAHiddenWindowCopiesItsValuesAtOnce() throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let usage = AgentContextUsage(modelContextWindow: 400_000, lastTotalTokens: 25000)

        viewModel.session(for: fixture.tabID).codexContextUsage = usage
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true, scope: .runtimeMetrics)

        XCTAssertEqual(viewModel.contextUsage, usage)
        XCTAssertEqual(redraws.total, 0)
    }

    func testHiddenWindowKeepsTheValuesOtherCodeReadsCurrent() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let session = viewModel.session(for: fixture.tabID)

        session.selectedModelRaw = "changed-model"
        session.selectedReasoningEffortRaw = "high"
        session.autoEditEnabled.toggle()
        viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Not drawn yet")

        XCTAssertEqual(viewModel.selectedModelRaw, "changed-model")
        XCTAssertEqual(viewModel.selectedReasoningEffortRaw, "high")
        XCTAssertEqual(viewModel.autoEditEnabled, session.autoEditEnabled)
        XCTAssertEqual(fixture.ui.composer.props.selectedModelRaw, "changed-model")
        XCTAssertEqual(viewModel.session(for: UUID()).selectedModelRaw, "changed-model", "A new chat copies the current model")
        XCTAssertEqual(fixture.lastRowText, "Start", "Rebuilding the rows waits")
        await viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(redraws.total, 0)

        updates.setVisible(true)
        XCTAssertEqual(fixture.lastRowText, "Not drawn yet")
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
    }

    func testApprovalInAHiddenWindowCanBeSeenAndAnsweredFromOutside() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let session = viewModel.session(for: fixture.tabID)
        session.claudeController = CompactRecordingNativeController()
        let approval = AgentApprovalRequest(
            requestID: .claudeControl("hidden-approval"), method: "permission", kind: .commandExecution,
            threadID: "thread", turnID: "turn", itemID: "item"
        )

        session.enqueuePendingApproval(approval)
        session.runState = .waitingForApproval
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)

        XCTAssertEqual(viewModel.pendingApproval, approval)
        XCTAssertEqual(viewModel.runState, .waitingForApproval)
        XCTAssertEqual(fixture.ui.runInteraction.snapshot.pendingApproval, approval)
        let links = viewModel.linkExecutionRuntime
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(for: fixture.endpoint, includeLocation: false))
        XCTAssertEqual(links.agentSessionLinkPendingInteraction(for: candidate).interaction?.id, approval.id)

        let outcome = try await links.agentSessionLinkRespondToPendingInteraction(
            for: candidate,
            request: .init(
                interactionID: approval.id,
                payload: AgentRunMCPToolService.parseResponsePayload(args: ["response": .string("accept")])
            ),
            authorize: { true }
        )

        XCTAssertEqual(outcome, .submitted(kind: .approval, decision: "accept"))
        XCTAssertNil(session.pendingApproval)
        XCTAssertNil(viewModel.pendingApproval)
        XCTAssertEqual(viewModel.runState, session.runState)
        XCTAssertNil(fixture.ui.runInteraction.snapshot.pendingApproval)
        XCTAssertEqual(redraws.total, 0, "Nothing was drawn while the window was hidden")
    }

    func testMessageToAHiddenWindowUsesTheModelAnOverseerChose() async throws {
        let controller = ModelRecordingController()
        let fixture = try makeFixture(claudeController: controller)
        let viewModel = fixture.viewModel
        let session = viewModel.session(for: fixture.tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        }
        routeClaudeRuns(in: fixture)
        let window = makeWindow()
        fixture.ui.screenUpdates.attach(to: window)
        fixture.ui.screenUpdates.setVisible(false)
        defer { fixture.ui.screenUpdates.attach(to: nil) }

        let catalog = AgentModelCatalogRuntime.shared
        catalog.record([
            AgentModelOption(
                rawValue: "hidden-window-model:high", displayName: "Hidden window model", description: nil,
                isPlaceholderDefault: false, isProviderDefault: false
            )
        ], for: .claudeCode, generation: catalog.productionGeneration(for: .claudeCode))
        defer { catalog.invalidate(.claudeCode) }
        let links = viewModel.linkExecutionRuntime
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(for: fixture.endpoint, includeLocation: false))
        let live = AgentSessionLinkSendLiveness(
            observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false
        )
        let change = await links.agentSessionLinkPerformSetModel(
            to: candidate,
            modelID: AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: "hidden-window-model:high").rawValue,
            liveness: { live }, availability: { .init() }, reauthorize: { .committed }
        )
        guard case .accepted = change else { return XCTFail("The model change was refused: \(change)") }
        XCTAssertEqual(viewModel.selectedModelRaw, "hidden-window-model:high")

        let delivery = await links.agentSessionLinkPerformSend(
            to: candidate,
            request: AgentSessionLinkSendRequest(
                linkID: UUID(), linkGeneration: 1,
                observerEndpoint: .init(
                    windowID: 2, workspaceID: UUID(), tabID: UUID(), sessionID: UUID(),
                    persistentBindingGeneration: UUID(), bindingTransitionGeneration: 1
                ),
                observerDisplayName: "Planning", message: "Run the tests", workflow: nil
            ),
            liveness: { live }, commitAuthorization: { .committed }
        )
        guard case .delivered = delivery else { return XCTFail("The message was refused: \(delivery)") }
        await session.agentTask?.value

        let models = await controller.models
        XCTAssertFalse(models.isEmpty, "The provider was never started")
        XCTAssertTrue(models.allSatisfy { $0?.hasPrefix("hidden-window-model") == true }, "\(models)")
        XCTAssertEqual(session.selectedModelRaw, "hidden-window-model:high")
        await viewModel.runService.cancelRun(
            tabID: fixture.tabID, session: session, completion: .terminalTeardownCompleted
        )
        session.saveDebounceTask?.cancel()
    }

    /// Stands in for the provider's own connection, which a run waits for before it starts.
    private func routeClaudeRuns(in fixture: Fixture) {
        let viewModel = fixture.viewModel
        let endpoint = fixture.endpoint
        viewModel.test_initializeRunService(
            connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
                if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
            },
            expectedPIDPolicyArmer: { _ in true }
        )
        let connectionID = UUID()
        viewModel.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
            guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
            return .init(
                runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
            )
        }
        viewModel.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
            token.connectionID == connectionID && tabID == endpoint.tabID
        }
    }

    /// The chat's own window is hidden throughout. One reader's window is visible, the other's hidden.
    func testReadersOfAHiddenChatGetNewTextAndBuildItOnceWhenShown() async throws {
        let fixture = try makeFixture()
        let viewModel = fixture.viewModel
        let ownerWindow = makeWindow(), visibleWindow = makeWindow(), hiddenWindow = makeWindow()
        let visibleUpdates = AgentWindowScreenUpdates(), hiddenUpdates = AgentWindowScreenUpdates()
        fixture.ui.screenUpdates.attach(to: ownerWindow)
        fixture.ui.screenUpdates.setVisible(false)
        visibleUpdates.attach(to: visibleWindow)
        hiddenUpdates.attach(to: hiddenWindow)
        hiddenUpdates.setVisible(false)
        defer {
            for updates in [fixture.ui.screenUpdates, visibleUpdates, hiddenUpdates] {
                updates.attach(to: nil)
            }
        }
        viewModel.session(for: fixture.tabID).runState = .running
        let ownerRedraws = Redraws(fixture.ui)
        let writer = try runtimeWriter(of: fixture)
        // The hidden reader subscribes first, so it would also be the first to build.
        let hidden = AgentRunningSessionTranscript(writer: writer, title: "Hidden", screenUpdates: hiddenUpdates)
        let visible = AgentRunningSessionTranscript(writer: writer, title: "Visible", screenUpdates: visibleUpdates)
        var redraws = 0
        let observation = hidden.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }

        for text in ["First", "Second"] {
            viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: text)
            try await AsyncTestWait.waitUntil("\(text) reaches the visible window") {
                visible.snapshot?.workingRows.last?.text == text
            }
        }
        XCTAssertEqual(ownerRedraws.total, 0, "The chat's own window stayed hidden")
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Start", "Rows aren't built for a hidden window")
        XCTAssertEqual(redraws, 0)

        hiddenUpdates.setVisible(true)
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Second")
        XCTAssertEqual(redraws, 1)

        hiddenUpdates.setVisible(false)
        hiddenUpdates.setVisible(true)
        XCTAssertEqual(redraws, 1, "Showing it again with nothing new draws nothing")

        hiddenUpdates.setVisible(false)
        viewModel.testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Third")
        try await AsyncTestWait.waitUntil("Third reaches the visible window") {
            visible.snapshot?.workingRows.last?.text == "Third"
        }
        XCTAssertEqual(redraws, 1)
        hiddenUpdates.setVisible(true)
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Third")
        XCTAssertEqual(redraws, 2)
    }

    func testEditingAnAnswerInAReadOnlyChatRedrawsOnceAndAtOnce() throws {
        let fixture = try makeFixture()
        var pending = AgentAskUserPendingState(interaction: AgentAskUserInteraction(
            questions: [AgentAskUserQuestion(id: "q", question: "Proceed?", options: [], allowsCustom: true)]
        ))
        fixture.viewModel.session(for: fixture.tabID).pendingAskUser = pending
        let updates = AgentWindowScreenUpdates()
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let transcript = try AgentRunningSessionTranscript(
            writer: runtimeWriter(of: fixture), title: "Read only", screenUpdates: updates
        )
        updates.run()
        var redraws = 0
        let observation = transcript.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }

        pending.draftsByQuestionID["q"] = AgentAskUserDraft(customResponse: "Yes")
        transcript.publishAnswers(pending)

        XCTAssertEqual(transcript.snapshot?.pendingInteraction, .askUser(pending))
        XCTAssertEqual(redraws, 1, "Typing doesn't wait for the display")
        updates.run()
        XCTAssertEqual(redraws, 1, "and isn't drawn again")
    }

    private func runtimeWriter(of fixture: Fixture) throws -> AgentSessionRuntimeStore.Writer {
        let resolved = fixture.viewModel.runtimeSessionStore.resolveWriter(
            workspaceID: fixture.endpoint.workspaceID, sessionID: fixture.endpoint.sessionID
        )
        guard case let .unique(writer) = resolved else {
            return try XCTUnwrap(nil, "Expected one writer, got \(resolved)")
        }
        return writer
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

/// A Claude runtime stand-in that records every model it is asked to use.
private actor ModelRecordingController: NativeAgentRuntimeControlling {
    private(set) var models: [String?] = []
    private var configuration = SessionLinkNativeConfigurationFixture()
    let events = AsyncStream<NativeAgentRuntimeEvent> { $0.finish() }
    let hasActiveSession = false
    let hasTurnInFlight = false

    func ensureEventsStreamReady() {}
    func resetEventsStreamForNewRun() {}

    func startOrResume(
        existingSessionID _: String?,
        model: String?,
        effortLevel _: NativeAgentRuntimeEffortLevel?,
        systemPromptOverride _: String?
    ) async throws -> NativeAgentRuntimeSessionRef {
        models.append(model)
        configuration.replaceProcess()
        return currentSessionRef()
    }

    func currentSessionRef() -> NativeAgentRuntimeSessionRef {
        NativeAgentRuntimeSessionRef(sessionID: "model-recording")
    }

    func applyModelAndEffort(model: String?, effortLevel _: NativeAgentRuntimeEffortLevel?) async throws {
        models.append(model)
        _ = configuration.apply()
    }

    func applyModelAndEffortWithProof(
        model: String?, effortLevel _: NativeAgentRuntimeEffortLevel?
    ) async throws -> NativeAgentRuntimeConfigurationApplication {
        models.append(model)
        return configuration.apply()
    }

    func sendUserMessage(_: String, configuration proof: NativeAgentRuntimeConfigurationProof) async throws -> UUID {
        try configuration.validate(proof)
        return UUID()
    }

    func sendUserMessage(_: String) async throws -> UUID {
        UUID()
    }

    func interruptTurn(reason _: String) -> NativeAgentRuntimeInterruptOutcome {
        .noTurnInFlight
    }

    func shutdown() {}
    func respondToPermissionRequest(id _: String, decision _: AgentApprovalDecision) {}
}
