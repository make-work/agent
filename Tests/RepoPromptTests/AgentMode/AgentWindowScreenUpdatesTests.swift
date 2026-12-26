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
    ) async throws -> Fixture {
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
        viewModel.ui.screenUpdates.pausesAutomaticDisplayLinkForTesting = true
        let workspace = await AgentSessionLinkEndpointTestSupport.installWorkspaceAndSync(on: viewModel, tabID: tabID, name: "Screen updates")
        try await loadChat(tabID: tabID, in: viewModel)
        let endpoint = try await AgentSessionLinkEndpointTestSupport.endpoint(viewModel, tabID: tabID)
        let fixture = Fixture(
            viewModel: viewModel, workspace: workspace, tabID: tabID,
            endpoint: endpoint
        )
        // Publish the chat once, so the counts below start from a chat that is already on screen.
        await viewModel.w25_testAppendMockTranscriptMessage(tabID: tabID, role: .user, text: "Start")
        await finishRebuild(of: tabID, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: without a window finished rows are shown at once")
        return fixture
    }

    private func finishRebuild(of tabID: UUID, in viewModel: AgentModeViewModel, publishes: Bool = true) async {
        let session = await viewModel.session(for: tabID)
        let snapshot = await viewModel.runtimeHost.w25RefreshDerivedTranscriptState(
            session: session,
            reason: .liveMutation,
            revision: viewModel.activeTranscriptPresentation.revision,
            restorationStore: viewModel.transcriptRestoration
        )
        viewModel.ui.statusPills.cacheBindingsSnapshot(snapshot)
        if publishes, viewModel.currentTabID == tabID {
            _ = viewModel.publishTranscriptPresentation(from: snapshot)
        }
    }

    /// `showLatest()` draws only after every refresh in flight has been applied, so none of them can pick up later rows.
    private func drawRefreshesInFlight(_ updates: AgentWindowScreenUpdates) async throws {
        let drawn = ObservableObjectPublisher()
        var isDrawn = false
        let observation = drawn.sink { isDrawn = true }
        defer { observation.cancel() }
        updates.redraw(drawn)
        updates.showLatest()
        try await AsyncTestWait.waitUntil("refreshes in flight are drawn") { isDrawn }
    }

    private func loadChat(tabID: UUID, in viewModel: AgentModeViewModel) async throws {
        let session = await viewModel.session(for: tabID)
        let binding = await viewModel.test_installPersistentSessionBinding(
            sessionID: UUID(), on: session, updateWorkspaceMetadata: true
        )
        _ = try XCTUnwrap(binding)
        await AgentSessionActor.run {
            session.selectedAgent = .claudeCode
            session.hasLoadedPersistedState = true
            session.recordRestorationAuthoritative(.persistedPayloadApplied)
            session.markCurrentBindingHydrated()
        }
    }

    func testRemovingTabReleasesPendingTurnAttachmentStorage() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let host = vm.runtimeHost
        let tabID = UUID()
        /// Isolate the presentation copy from runtime ownership and persistence.
        func projectPendingTurn() async {
            let (session, snapshot) = await AgentSessionActor.run {
                let session = AgentTabSession(tabID: tabID)
                session.pendingTaggedFileAttachments = [
                    .init(relativePath: "file", displayName: String(repeating: "attachment", count: 512))
                ]
                return (session, host.w25_makeTabSessionSnapshot(session))
            }
            vm.w25_applyTabSessionSnapshot(snapshot, staging: session)
        }
        await projectPendingTurn()
        // A long native Swift string bridges to its heap storage on macOS.
        weak var payload: NSString?
        autoreleasepool {
            payload = vm.w25_tabSessionSnapshotsByTabID[tabID]?.pendingUserTurnState.taggedFileAttachments.first?.displayName as NSString?
        }
        autoreleasepool { XCTAssertEqual(payload?.length, 5120) }
        vm.w25_removeSessionMirrorOnly(tabID: tabID)
        XCTAssertNil(payload)
    }

    func testFinishedPerTabTasksRemoveOnlyTheirOwnEntry() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let newer = (id: UUID(), task: Task<Void, Never> {})

        let tabID = fixture.tabID
        vm.renameSession(tabID: tabID, to: "First name")
        try await XCTUnwrap(vm.w25_renamePersistenceTasksByTabID[tabID]).task.value
        XCTAssertNil(vm.w25_renamePersistenceTasksByTabID[tabID])
        vm.renameSession(tabID: tabID, to: "Second name")
        let olderRename = try XCTUnwrap(vm.w25_renamePersistenceTasksByTabID[tabID])
        vm.w25_renamePersistenceTasksByTabID[tabID] = newer
        await olderRename.task.value
        XCTAssertEqual(vm.w25_renamePersistenceTasksByTabID[tabID]?.id, newer.id)

        // Only a chat that has not started can choose a start location, so each check uses a new one.
        let firstTabID = UUID(), secondTabID = UUID()
        vm.test_setCurrentTabIDOverride(firstTabID)
        vm.selectInitialStartLocation(.newWorktree, for: firstTabID)
        try await XCTUnwrap(vm.w25_pendingInitialStartLocationTasks[firstTabID]).task.value
        XCTAssertNil(vm.w25_pendingInitialStartLocationTasks[firstTabID])
        vm.test_setCurrentTabIDOverride(secondTabID)
        vm.selectInitialStartLocation(.newWorktree, for: secondTabID)
        let olderSelection = try XCTUnwrap(vm.w25_pendingInitialStartLocationTasks[secondTabID])
        vm.w25_pendingInitialStartLocationTasks[secondTabID] = newer
        await olderSelection.task.value
        XCTAssertEqual(vm.w25_pendingInitialStartLocationTasks[secondTabID]?.id, newer.id)
    }

    func testLateFullSnapshotCannotHideNewSessionOrReplaceItsHost() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let host = vm.runtimeHost
        let scopeID = await host.scope.id
        let earlier = await host.w25_bootstrapSnapshot()
        let tabID = UUID()
        let sessionID = UUID()
        let session = await AgentSessionActor.run {
            let session = AgentTabSession(tabID: tabID)
            session.testInstallPersistentSessionBinding(sessionID: sessionID)
            session.hasLoadedPersistedState = true
            return session
        }
        await vm.installRuntimeSessionAsync(session)
        defer { vm.removeRuntimeSession(tabID: tabID) }
        vm.w25_applyBootstrapSnapshot(earlier)
        XCTAssertTrue(vm.sessions[tabID] === session)
        XCTAssertEqual(AgentModeViewModel.w25_liveWorktreeBindingsBySessionID[sessionID]?.scopeID, scopeID)

        let other = try await makeFixture()
        let foreign = await other.viewModel.runtimeHost.w25_bootstrapSnapshot()
        vm.w25_applyBootstrapSnapshot(foreign)
        XCTAssertEqual(vm.w25_runtimeScopeID, scopeID)
        XCTAssertTrue(vm.sessions[tabID] === session)
        XCTAssertNil(vm.sessions[other.tabID])
    }

    func testRetiredSessionRefreshCannotRestoreMembershipOrDisplaceReplacement() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let host = vm.runtimeHost
        let tabID = fixture.tabID
        let retired = try XCTUnwrap(vm.sessions[tabID])
        await AgentSessionActor.run {
            retired.pendingTaggedFileAttachments = [.init(relativePath: "old", displayName: "Retired")]
        }
        vm.removeRuntimeSession(tabID: tabID)
        await vm.w25_sessionMutationTailTask?.value

        /// Resume a run-state refresh captured before removal, then deliver the queued notifications.
        func deliverLateRefresh() async {
            let late = await host.w25PrepareUpdateBindingsSnapshot(
                session: retired, rebuildsTranscript: true, currentTabID: tabID, allowHeadlessFallback: false,
                currentPresentationTabID: tabID, hasWorkspaceManager: true, activeSessionIDForTab: nil,
                revision: vm.activeTranscriptPresentation.revision, restorationStore: vm.transcriptRestoration,
                includeDebugSummary: false
            )
            XCTAssertFalse(vm.cacheCurrentBindings(late))
            vm.w25_applySessionSnapshotChange(tabID: tabID)
            vm.w25_applyAllTabSessionSnapshots()
        }
        await deliverLateRefresh()
        XCTAssertNil(host.w25_liveSession(for: tabID))
        XCTAssertNil(host.w25_cachedTabSnapshot(for: tabID))
        XCTAssertNil(vm.sessions[tabID])
        XCTAssertNil(vm.w25_tabSessionSnapshotsByTabID[tabID])

        try await loadChat(tabID: tabID, in: vm)
        let replacement = try XCTUnwrap(vm.sessions[tabID])
        XCTAssertFalse(replacement === retired)
        await vm.w25_testAppendMockTranscriptMessage(tabID: tabID, role: .user, text: "Replacement")
        await finishRebuild(of: tabID, in: vm)
        await deliverLateRefresh()
        XCTAssertTrue(host.w25_liveSession(for: tabID) === replacement)
        XCTAssertTrue(vm.sessions[tabID] === replacement)
        XCTAssertEqual(vm.w25_tabSessionSnapshotsByTabID[tabID]?.sessionObjectID, ObjectIdentifier(replacement))
        let visible = await vm.fetchVisibleTabPresentationSnapshot(for: tabID)
        XCTAssertEqual(visible?.presentation.visibleRows.last?.text, "Replacement")
        XCTAssertEqual(fixture.lastRowText, "Replacement")
    }

    func testLateTabMetadataPreservesReplacementAndReboundTranscript() async throws {
        for replaceObject in [true, false] {
            let fixture = try await makeFixture()
            let vm = fixture.viewModel
            let host = vm.runtimeHost
            let tabID = fixture.tabID
            // The pane only presents archived blocks for the installed session-index owner.
            let workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
            let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: workspace.id, activationEpoch: 1)
            vm.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: workspace)
            let original = try XCTUnwrap(vm.sessions[tabID])
            let captured = await host.w25_tabSessionSnapshot(forTabID: tabID)
            let late = try XCTUnwrap(captured)
            let binding = try XCTUnwrap(late.persistentBinding)
            if replaceObject {
                vm.removeRuntimeSession(tabID: tabID)
                await vm.w25_sessionMutationTailTask?.value
                vm.w25_applyTabSessionSnapshot(late)
                XCTAssertNil(vm.w25_tabSessionSnapshotsByTabID[tabID])
            }
            let current = await vm.session(for: tabID)
            XCTAssertEqual(current !== original, replaceObject)
            let rebound = AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: binding.sessionID, workspaceID: binding.workspaceID)
            let bindings = await AgentSessionActor.run {
                _ = current.beginPersistentBindingTransition()
                current.installPersistentSessionBinding(rebound)
                current.hasLoadedPersistedState = true
                current.recordRestorationAuthoritative(.persistedPayloadApplied)
                current.markCurrentBindingHydrated()
                var history = AgentTranscriptIO.buildTranscript(
                    from: [.user("Earlier"), .assistant("History")], terminalState: .completed, compact: false
                )
                history.turns[0].retentionTier = .archived
                let live = AgentTranscriptIO.buildTranscript(from: [.user("Current", sequenceIndex: 3)], terminalState: .running, compact: false)
                let transcript = AgentTranscript(turns: history.turns + live.turns, nextSequenceIndex: 4)
                AgentSessionTranscriptRefreshRuntime.applyTranscriptPresentation(transcript, to: current)
                host.w25_refreshSnapshotCache(for: current)
                return host.w25BuildBindingsSnapshot(for: current, revision: 1, restorationStore: nil)
            }
            let archive = bindings.transcriptFacts.archivedTranscriptSnapshot.blocks
            XCTAssertFalse(archive.isEmpty)
            // Transcript delivery can win the race with the metadata for the new binding.
            vm.w25ApplyBindingsSnapshot(bindings)
            XCTAssertEqual(fixture.ui.transcript.snapshot.archivedBlocks, archive)
            vm.w25_applySessionSnapshotChange(tabID: tabID)
            vm.w25_applyTabSessionSnapshot(late)
            vm.syncTranscriptUIState()
            XCTAssertTrue(vm.sessions[tabID] === current)
            XCTAssertEqual(vm.w25_tabIDBySessionObjectID[ObjectIdentifier(current)], tabID)
            XCTAssertEqual(vm.w25_tabSessionSnapshotsByTabID[tabID]?.persistentBinding, rebound)
            XCTAssertEqual(fixture.ui.statusPills.cachedBindingsSnapshot(for: tabID)?.persistentSessionBindingIdentity, rebound)
            XCTAssertEqual(fixture.ui.transcript.snapshot.archivedBlocks, archive)
            XCTAssertEqual(fixture.lastRowText, "Current")
        }
    }

    func testClosedTabRejectsLateTranscriptEvenAfterTabIDIsReused() async throws {
        let fixture = try await makeFixture()
        let vm = fixture.viewModel
        let tabID = fixture.tabID
        let cache = fixture.ui.statusPills
        let late = try XCTUnwrap(cache.cachedBindingsSnapshot(for: tabID))
        XCTAssertEqual(late.transcriptPresentation.visibleRows.last?.text, "Start")
        vm.removeRuntimeSession(tabID: tabID)
        XCTAssertNil(cache.cachedBindingsSnapshot(for: tabID))
        XCTAssertNil(cache.cachedTranscriptFacts(for: tabID))
        vm.w25ApplyBindingsSnapshot(late)
        XCTAssertNil(cache.cachedBindingsSnapshot(for: tabID))

        let replacement = await AgentSessionActor.run { AgentTabSession(tabID: tabID) }
        await vm.installRuntimeSessionAsync(replacement)
        let current = await vm.runtimeHost.w25BuildBindingsSnapshot(
            for: replacement, revision: vm.activeTranscriptPresentation.revision, restorationStore: vm.transcriptRestoration
        )
        vm.w25ApplyUpdateBindingsSnapshot(current)
        vm.w25ApplyUpdateBindingsSnapshot(late)
        XCTAssertEqual(cache.cachedBindingsSnapshot(for: tabID)?.sessionIdentity, ObjectIdentifier(replacement))
        XCTAssertEqual(cache.cachedTranscriptFacts(for: tabID)?.sessionIdentity, ObjectIdentifier(replacement))
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func changeChatSidebarAndLink(_ fixture: Fixture, times: Int, afterEach: () async -> Void = {}) async {
        for index in 1 ... times {
            await fixture.viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Message \(index)")
            fixture.ui.sessionSidebar.refresh()
            var pills = fixture.ui.statusPills.snapshot
            pills.keepAlive = .init(endpoint: fixture.endpoint, enabled: true, requiresOversight: false, intervalSeconds: index)
            fixture.ui.statusPills.update(pills)
            await afterEach()
        }
    }

    func testChatOfAClosedWindowStillRebuildsInTheBackground() async {
        weak var closed: AgentModeViewModel?
        let (host, session): (AgentSessionRuntimeHost, AgentTabSession) = await {
            let viewModel = AgentModeViewModel(
                testWindowID: 84,
                codexControllerFactory: { _, _, _, _, _, _ in
                    LifecycleNoopCodexController(recorder: LifecycleRecorder())
                }
            )
            await viewModel.test_ensureRuntimeBootstrapped()
            viewModel.test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager = true
            closed = viewModel
            return await (viewModel.runtimeHost, viewModel.session(for: UUID()))
        }()
        defer { withExtendedLifetime(host) {} }
        XCTAssertNil(closed, "precondition: only the host keeps the chat")

        await AgentSessionActor.run {
            session.appendItem(.user("Question"))
            XCTAssertNotNil(session.derivedTranscriptRefreshTask, "The rebuild is scheduled, not done on the main thread")
            XCTAssertTrue(session.transcript.turns.isEmpty)
            session.derivedTranscriptRefreshTask?.cancel()
        }
    }

    func testManyChangesInOneDisplayRefreshRedrawEachStoreOnce() async throws {
        let fixture = try await makeFixture()
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let sidebarRevision = fixture.ui.sessionSidebar.snapshot.rowContentRevision

        await changeChatSidebarAndLink(fixture, times: 100)

        await finishRebuild(of: fixture.tabID, in: fixture.viewModel)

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
        let fixture = try await makeFixture()
        let redraws = Redraws(fixture.ui)

        await changeChatSidebarAndLink(fixture, times: 100) { await finishRebuild(of: fixture.tabID, in: fixture.viewModel) }

        for count in [redraws.transcript, redraws.statusPills, redraws.sidebar] {
            XCTAssertGreaterThanOrEqual(count, 100)
        }
        XCTAssertEqual(fixture.lastRowText, "Message 100")

        await fixture.viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Last")
        await fixture.viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(fixture.lastRowText, "Last", "The background rebuild shows its rows without another change")
    }

    func testReadingRightAfterAnUrgentRefreshCanFinishItFirst() async throws {
        let fixture = try await makeFixture()
        let store = fixture.viewModel.runtimeSessionStore
        await AgentSessionActor.run {
            store.observation.test_beforeBackgroundRebuild = {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer {
            Task { @AgentSessionActor in
                store.observation.test_beforeBackgroundRebuild = nil
            }
        }
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }

        await fixture.viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Newest")
        await finishRebuild(of: fixture.tabID, in: fixture.viewModel, publishes: false)
        await AgentSessionActor.run { store.observation.test_beforeBackgroundRebuild = nil }
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: the refresh waits for the display")
        fixture.viewModel.flushPendingUIRefresh()
        try await AsyncTestWait.waitUntil("flush finishes waiting refresh before display") {
            fixture.lastRowText == "Newest"
        }

        XCTAssertEqual(fixture.lastRowText, "Newest")
    }

    func testSwitchingChatsWhileARefreshWaitsShowsOnlyTheNewChat() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let other = ComposeTabState(name: "Other")
        var workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
        workspace.composeTabs.append(other)
        fixture.workspace.workspaces = [workspace]
        try await loadChat(tabID: other.id, in: viewModel)
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.run()
        let redraws = Redraws(fixture.ui)

        await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Old chat")
        XCTAssertEqual(fixture.lastRowText, "Start", "precondition: the old chat's refresh is waiting")
        viewModel.test_setCurrentTabIDOverride(other.id)
        await viewModel.w25_testAppendMockTranscriptMessage(tabID: other.id, role: .user, text: "New chat")

        try await AsyncTestWait.waitUntil("switching chats updates active tab without waiting for display") {
            fixture.ui.transcript.snapshot.currentTabID == other.id
        }
        XCTAssertEqual(fixture.ui.transcript.snapshot.currentTabID, other.id, "Which chat is shown can't wait")
        await finishRebuild(of: other.id, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "New chat")
        await finishRebuild(of: fixture.tabID, in: viewModel)
        XCTAssertEqual(fixture.lastRowText, "New chat", "A late rebuild of the old chat isn't shown")
        updates.run()
        XCTAssertEqual(fixture.ui.transcript.snapshot.currentTabID, other.id)
        XCTAssertEqual(fixture.lastRowText, "New chat")
        XCTAssertEqual(redraws.transcript, 1)
    }

    /// Hold the background rebuild gate so the scheduled rebuild cannot complete before `finishRebuild` replaces it.
    func testOwnMessageIsShownBeforeItsRebuildAndDrawnOnce() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let session = await viewModel.session(for: fixture.tabID)
        let store = viewModel.runtimeSessionStore
        await AgentSessionActor.run {
            store.observation.test_beforeBackgroundRebuild = {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer {
            Task { @AgentSessionActor in
                store.observation.test_beforeBackgroundRebuild = nil
            }
        }
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.run()
        let redraws = Redraws(fixture.ui)

        await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Mine")
        updates.run()
        try await AsyncTestWait.waitUntil("own message projection lands before rebuild finishes") {
            fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text) == ["Start", "Mine"]
        }
        updates.run()

        let (hasRefreshTask, turnCountBefore, latestItemID) = await AgentSessionActor.run {
            (session.derivedTranscriptRefreshTask != nil, session.transcript.turns.count, session.items.last?.id)
        }
        XCTAssertTrue(hasRefreshTask, "precondition: the rebuild has not ended")
        XCTAssertEqual(turnCountBefore, 1, "precondition: the rebuild has not ended")
        XCTAssertEqual(fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text), ["Start", "Mine"])
        XCTAssertEqual(
            fixture.ui.transcript.snapshot.presentation.metadata.latestUserMessageID, latestItemID,
            "The view scrolls to the message"
        )
        XCTAssertEqual(redraws.transcript, 1)

        await finishRebuild(of: fixture.tabID, in: viewModel)
        await AgentSessionActor.run { store.observation.test_beforeBackgroundRebuild = nil }
        updates.run()
        let turnCountAfter = await AgentSessionActor.run { session.transcript.turns.count }
        XCTAssertEqual(turnCountAfter, 2)
        XCTAssertEqual(fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text), ["Start", "Mine"])
        XCTAssertEqual(redraws.transcript, 1, "The finished rebuild changes nothing on screen")
    }

    func testSwitchingChatsBeforeARebuildEndsKeepsEachMessageInItsChat() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let store = viewModel.runtimeSessionStore
        await AgentSessionActor.run {
            store.observation.test_beforeBackgroundRebuild = {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer {
            Task { @AgentSessionActor in
                store.observation.test_beforeBackgroundRebuild = nil
            }
        }
        let other = ComposeTabState(name: "Other")
        var workspace = try XCTUnwrap(fixture.workspace.activeWorkspace)
        workspace.composeTabs.append(other)
        fixture.workspace.workspaces = [workspace]
        try await loadChat(tabID: other.id, in: viewModel)
        func shownRows() -> [String] {
            fixture.ui.transcript.snapshot.presentation.visibleRows.map(\.text)
        }

        await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Mine")
        let sessionBefore = await viewModel.session(for: fixture.tabID)
        let turnsBefore = await AgentSessionActor.run { sessionBefore.transcript.turns.count }
        XCTAssertEqual(turnsBefore, 1, "precondition: the rebuild has not ended")
        viewModel.test_setCurrentTabIDOverride(other.id)
        await viewModel.w25_testAppendMockTranscriptMessage(tabID: other.id, role: .user, text: "Theirs")
        try await AsyncTestWait.waitUntil("new chat shows only its message") {
            shownRows() == ["Theirs"]
        }
        XCTAssertEqual(shownRows(), ["Theirs"])

        await finishRebuild(of: fixture.tabID, in: viewModel)
        await AgentSessionActor.run { store.observation.test_beforeBackgroundRebuild = nil }
        XCTAssertEqual(shownRows(), ["Theirs"])

        viewModel.test_setCurrentTabIDOverride(fixture.tabID)
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
        try await AsyncTestWait.waitUntil("switching back shows the first chat's rows") {
            shownRows() == ["Start", "Mine"]
        }
        XCTAssertEqual(shownRows(), ["Start", "Mine"])
    }

    func testAnswersStayOnTheCardUntilTheSessionHasTakenThem() async throws {
        let store = AgentRunInteractionUIStore()
        let question = AgentAskUserInteraction(questions: [
            AgentAskUserQuestion(
                id: "q", question: "Which?", options: [.init(label: "Test"), .init(label: "Review")], allowsMultiple: true
            )
        ])
        func answers(_ labels: [String]) -> AgentAskUserPendingState {
            AgentAskUserPendingState(
                interaction: question, draftsByQuestionID: ["q": AgentAskUserDraft(selectedOptionLabels: labels)]
            )
        }
        func shown() -> [String]? {
            store.pendingAskUser(id: question.id)?.draftsByQuestionID["q"]?.selectedOptionLabels
        }
        func showSessionState(_ labels: [String]) {
            var snapshot = AgentRunInteractionUISnapshot.empty
            snapshot.pendingAskUser = answers(labels)
            store.update(snapshot)
        }
        showSessionState([])

        // Nothing suspends between the edits, so the session has taken neither.
        var received: [[String]] = []
        for label in ["Test", "Review"] {
            let labels = try XCTUnwrap(shown()) + [label]
            store.answerEdits.edit(answers(labels)) {
                received.append(labels)
                return answers(labels)
            }
        }
        XCTAssertEqual(shown(), ["Test", "Review"])
        showSessionState(["Test"])
        XCTAssertEqual(shown(), ["Test", "Review"], "Older session state doesn't undo a newer answer")

        await withCheckedContinuation { (submitted: CheckedContinuation<Void, Never>) in
            store.answerEdits.submit {
                submitted.resume()
                return nil
            }
        }
        XCTAssertEqual(received, [["Test"], ["Test", "Review"]], "The submission comes after every edit")

        store.answerEdits.edit(answers([])) { answers(["Test", "Review"]) }
        XCTAssertEqual(shown(), [])
        try await AsyncTestWait.waitUntil("a refused edit gives way to the session's answers") {
            shown() == ["Test", "Review"]
        }
    }

    func testSubmitAfterARefusedEditAsksAgainInsteadOfSendingTheOlderAnswer() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let session = await viewModel.session(for: fixture.tabID)
        let rawCommand = try await viewModel.runtimeCommand(sessionID: fixture.endpoint.sessionID)
        let command = try XCTUnwrap(rawCommand)
        let rawRuntime = await AgentSessionActor.run { viewModel.test_interactions }
        let runtime = try XCTUnwrap(rawRuntime)
        let question = AgentAskUserInteraction(questions: [
            AgentAskUserQuestion(id: "q", question: "Go on?", options: [.init(label: "Yes"), .init(label: "No")]),
            AgentAskUserQuestion(id: "when", question: "When?", options: [.init(label: "Now"), .init(label: "Later")])
        ])
        let asking = Task { try await runtime.askUser(command: command, interaction: question) }
        defer { asking.cancel() }
        let card = fixture.ui.runInteraction
        try await AsyncTestWait.waitUntil("the question is shown") { card.pendingAskUser(id: question.id) != nil }

        let host = viewModel.runtimeHost
        let approvalStore = viewModel.applyEditsApprovalStore
        let sessionID = fixture.endpoint.sessionID
        func shown(_ questionID: String) -> [String]? {
            card.pendingAskUser(id: question.id)?.draftsByQuestionID[questionID]?.selectedOptionLabels
        }
        func answer(_ questionID: String, _ label: String, refused: Bool = false) throws {
            let draft = AgentAskUserDraft(selectedOptionLabels: [label])
            var edited = try XCTUnwrap(card.pendingAskUser(id: question.id))
            edited.draftsByQuestionID[questionID] = draft
            card.answerEdits.edit(edited) {
                if refused { return nil }
                return await host.w25_updateAskUserDraft(
                    sessionID: sessionID, approvalStore: approvalStore,
                    interactionID: question.id, questionID: questionID, draft: draft
                )
            }
        }
        func submit() throws {
            let answers = try XCTUnwrap(card.pendingAskUser(id: question.id)).draftsByQuestionID
            card.answerEdits.submit {
                await host.w25_resolveAskUserResponse(
                    sessionID: sessionID, approvalStore: approvalStore, interactionID: question.id, shown: answers
                )
            }
        }

        try answer("q", "Yes")
        try answer("when", "Later")
        // The refused answer is the last one before Submit, then one the session takes comes in between.
        for answersAnother in [false, true] {
            try answer("q", "No", refused: true)
            if answersAnother { try answer("when", "Now") }
            XCTAssertEqual(shown("q"), ["No"])
            try submit()
            try await AsyncTestWait.waitUntil("the card shows the session's answer again") { shown("q") == ["Yes"] }
            let openQuestion = await AgentSessionActor.run { session.pendingAskUser?.id }
            XCTAssertEqual(openQuestion, question.id, "Nothing was submitted")
        }

        try answer("q", "No")
        try answer("when", "Now")
        try submit()
        let response = try await asking.value
        XCTAssertEqual(response.answersByQuestionID["q"]?.answers, ["No"])
        XCTAssertEqual(response.answersByQuestionID["when"]?.answers, ["Now"])
    }

    func testTwoCardsEditingTheSameSnapshotPreserveIndependentSelections() async throws {
        let fixture = try await makeFixture()
        let model = fixture.viewModel
        let sessionID = fixture.endpoint.sessionID
        let rawCommand = try await model.runtimeCommand(sessionID: sessionID)
        let command = try XCTUnwrap(rawCommand)
        let rawRuntime = await AgentSessionActor.run { model.test_interactions }
        let runtime = try XCTUnwrap(rawRuntime)
        let question = AgentAskUserInteraction(questions: [
            AgentAskUserQuestion(id: "q", question: "Which?", options: [.init(label: "A"), .init(label: "B")], allowsMultiple: true)
        ])
        let asking = Task { try await runtime.askUser(command: command, interaction: question) }
        defer { asking.cancel() }
        try await AsyncTestWait.waitUntil("the question is shown") { fixture.ui.runInteraction.pendingAskUser(id: question.id) != nil }
        func edit(_ labels: [String], from base: [String]) async -> [String]? {
            let updated = await model.runtimeHost.w25_updateAskUserDraft(
                sessionID: sessionID, approvalStore: model.applyEditsApprovalStore, interactionID: question.id, questionID: "q",
                draft: .init(selectedOptionLabels: labels), editing: .init(selectedOptionLabels: base)
            )
            return updated?.draftsByQuestionID["q"]?.selectedOptionLabels
        }
        let first = await edit(["B"], from: [])
        let both = await edit(["A"], from: [])
        let remaining = await edit([], from: ["B"])
        XCTAssertEqual(first, ["B"])
        XCTAssertEqual(both, ["A", "B"])
        XCTAssertEqual(remaining, ["A"])
    }

    func testTwoAnswerEditsBeforeARedrawKeepBothAndRedrawOnce() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let session = await viewModel.session(for: fixture.tabID)
        let rawCommand = try await viewModel.runtimeCommand(sessionID: fixture.endpoint.sessionID)
        let command = try XCTUnwrap(rawCommand)
        let rawRuntime = await AgentSessionActor.run { viewModel.test_interactions }
        let runtime = try XCTUnwrap(rawRuntime)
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
            try await AgentSessionActor.run {
                var draft = try XCTUnwrap(session.pendingAskUser?.draftsByQuestionID["q"])
                draft.selectedOptionLabels.append(label)
                XCTAssertTrue(runtime.updateAskUserDraft(
                    command: command, interactionID: question.id, questionID: "q", draft: draft
                ))
            }
        }

        try await AsyncTestWait.waitUntil("both answer edits reach the run-interaction store") {
            fixture.ui.runInteraction.snapshot.pendingAskUser?.draftsByQuestionID["q"]?.selectedOptionLabels == ["Test", "Review"]
        }
        XCTAssertEqual(redraws.runInteraction, 0)
        XCTAssertEqual(
            fixture.ui.runInteraction.snapshot.pendingAskUser?.draftsByQuestionID["q"]?.selectedOptionLabels, ["Test", "Review"]
        )
        updates.run()
        XCTAssertEqual(redraws.runInteraction, 1)

        let resolved = try await AgentSessionActor.run {
            try runtime.resolveAskUserResponse(command: command, interactionID: question.id, skipAll: false)
        }
        XCTAssertTrue(resolved)
        let response = try await asking.value
        XCTAssertEqual(response.answersByQuestionID["q"]?.answers, ["Test", "Review"])
    }

    /// Makes the same calls as the local question card, with no suspension between the clicks and Submit.
    func testLocalQuestionSubmitDeliversTheAnswerShownAfterReselecting() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let host = viewModel.runtimeHost
        let approvalStore = viewModel.applyEditsApprovalStore
        let sessionID = fixture.endpoint.sessionID
        let rawCommand = try await viewModel.runtimeCommand(sessionID: sessionID)
        let command = try XCTUnwrap(rawCommand)
        let rawRuntime = await AgentSessionActor.run { viewModel.test_interactions }
        let runtime = try XCTUnwrap(rawRuntime)
        let question = AgentAskUserInteraction(questions: [
            AgentAskUserQuestion(id: "q", question: "Which?", options: [.init(label: "A"), .init(label: "B")], allowsMultiple: true)
        ])
        let asking = Task { try await runtime.askUser(command: command, interaction: question) }
        defer { asking.cancel() }
        try await AsyncTestWait.waitUntil("the question is shown") {
            fixture.ui.runInteraction.snapshot.pendingAskUser?.id == question.id
        }

        let card = fixture.ui.runInteraction
        var shown: [[String]] = []
        for label in ["A", "B", "B", "B"] {
            var pending = try XCTUnwrap(card.pendingAskUser(id: question.id))
            var draft = pending.draftsByQuestionID["q"] ?? AgentAskUserDraft()
            if draft.selectedOptionLabels.contains(label) {
                draft.selectedOptionLabels.removeAll { $0 == label }
            } else {
                draft.selectedOptionLabels.append(label)
            }
            let edited = draft
            pending.draftsByQuestionID["q"] = edited
            card.answerEdits.edit(pending) {
                await host.w25_updateAskUserDraft(
                    sessionID: sessionID, approvalStore: approvalStore, interactionID: question.id, questionID: "q", draft: edited
                )
            }
            shown.append(card.pendingAskUser(id: question.id)?.draftsByQuestionID["q"]?.selectedOptionLabels ?? [])
        }
        let answers = try XCTUnwrap(card.pendingAskUser(id: question.id)).draftsByQuestionID
        card.answerEdits.submit {
            await host.w25_resolveAskUserResponse(
                sessionID: sessionID, approvalStore: approvalStore, interactionID: question.id, shown: answers
            )
        }
        XCTAssertEqual(shown, [["A"], ["A", "B"], ["A"], ["A", "B"]])

        try await AsyncTestWait.waitUntil("the answer is submitted") {
            fixture.ui.runInteraction.snapshot.pendingAskUser == nil
        }
        let response = try await asking.value
        XCTAssertFalse(response.skipped)
        XCTAssertEqual(response.answersByQuestionID["q"]?.selectedOptions, shown.last)
    }

    func testUserSidebarChangesRedrawAtOnce() async throws {
        let fixture = try await makeFixture()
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
        let fixture = try await makeFixture()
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
                await viewModel.w25_testAppendStreamingAssistantDelta(tabID: fixture.tabID, delta: "\(round).\(part) ", urgentUIRefresh: false)
                if round == 1, part == 1 {
                    XCTAssertNotNil(viewModel.uiRefreshTask, "precondition: streaming asked for a refresh")
                }
            }
            if round == 1 {
                try await AsyncTestWait.waitUntil("the streaming wait ends") { viewModel.uiRefreshTask == nil }
            }
        }
        await viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(redraws.total, 0)

        updates.setVisible(true)
        try await AsyncTestWait.waitUntil("visible window catches up streamed rows") {
            fixture.lastRowText?.contains("2.20") == true && redraws.transcript == 1
        }

        XCTAssertEqual(redraws.transcript, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
        XCTAssertTrue(try XCTUnwrap(fixture.lastRowText).contains("2.20"))
    }

    func testInactiveWorkspaceSaveDoesNotFlushDirtyForegroundChat() async throws {
        let fixture = try await makeFixture()
        let model = fixture.viewModel
        let manager = fixture.workspace
        let active = try XCTUnwrap(manager.activeWorkspace)
        let inactive = WorkspaceModel(name: "Background", repoPaths: [])
        manager.workspaces.append(inactive)
        model.promptManager = manager.promptViewModel
        model.test_setAgentSessionSaver { _, _, _ in FileManager.default.temporaryDirectory.appendingPathComponent("chat.json") }
        model.test_setSuppressesAgentSessionPersistence(false)
        let session = await model.session(for: fixture.tabID)
        await AgentSessionActor.run { session.isDirty = true }
        let previous = manager.beforeSaveListeners.count
        model.test_setupObservers()
        let listener = try XCTUnwrap(manager.beforeSaveListeners.dropFirst(previous).first)

        listener.listener(inactive)
        XCTAssertTrue(model.workspaceSaveFlushTasks.isEmpty)
        listener.listener(active)
        XCTAssertEqual(model.workspaceSaveFlushTasks.count, 1)
        for task in model.workspaceSaveFlushTasks.values {
            await task.value
        }
    }

    func testWorkspaceFlushCapturesOnlyTheCurrentWorkspaceAndTab() async throws {
        let fixture = try await makeFixture()
        let model = fixture.viewModel
        var active = try XCTUnwrap(fixture.workspace.activeWorkspace)
        // An unloaded tab exercises capture without starting a disk write.
        let tabID = UUID()
        model.test_currentTabIDOverride = tabID
        model.test_setSuppressesAgentSessionPersistence(false)
        active.composeTabs = (0 ..< 300).map { ComposeTabState(id: UUID(), name: "Other \($0)") }
        active.composeTabs.append(ComposeTabState(id: tabID, name: "Target"))
        fixture.workspace.workspaces = [active] + (0 ..< 34).map { WorkspaceModel(name: "Other \($0)", repoPaths: []) }
        let host = model.runtimeHost
        let before = await AgentSessionActor.run { host.w25Aux.workspaceInputs }
        model.persistCurrentSession()
        let flush = try XCTUnwrap(model.workspaceSaveFlushTasks.values.first)
        await flush.value
        let after = await AgentSessionActor.run { host.w25Aux.workspaceInputs }
        XCTAssertEqual(after.tabNamesByID[tabID], "Target")
        XCTAssertEqual(after.tabNamesByID.count, before.tabNamesByID.count + 1)
        XCTAssertEqual(Set(after.workspacesByID.keys), Set(before.workspacesByID.keys).union([active.id]))
        XCTAssertEqual(after.sessionNamesBySessionID, before.sessionNamesBySessionID)
    }

    func testHiddenSidebarVisitsOnlyChangedWritersUntilShown() async throws {
        let fixture = try await makeFixture()
        let model = fixture.viewModel
        var active = try XCTUnwrap(fixture.workspace.activeWorkspace)
        let tabs = (0 ..< 300).map { ComposeTabState(id: UUID(), name: "Chat \($0)", activeAgentSessionID: UUID()) }
        active.composeTabs = tabs
        fixture.workspace.workspaces = [active]
        let owner = AgentModeViewModel.SessionIndexOwner(workspaceID: active.id, activationEpoch: 1)
        model.test_installSessionIndexSnapshot([:], owner: owner, latestOwner: owner, activeWorkspace: active)
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        updates.setVisible(false)
        model.syncSidebarUIState(refresh: true, reason: .sessionList)
        let baseline = model.test_sidebarWriterLookups
        for _ in 0 ..< 100 {
            model.syncSidebarUIState(refresh: true, reason: .sessionIndex)
            model.syncSidebarUIState(refresh: true, reason: .sortDates)
        }
        XCTAssertEqual(model.test_sidebarWriterLookups, baseline)
        model.syncSidebarUIState(refresh: true, reason: .sessionList, changedTabIDs: [tabs[42].id])
        XCTAssertEqual(model.test_sidebarWriterLookups, baseline + 1)
        updates.setVisible(true)
        updates.run()
        XCTAssertEqual(model.test_sidebarWriterLookups, baseline + 1 + tabs.count)
        XCTAssertEqual(model.lastSidebarContentFingerprint?.tabMetadataSignatures.map(\.tabID), tabs.map(\.id))
    }

    func testSidebarRowsAreComparedOnceAndReadersStillGetCurrentRows() async throws {
        let fixture = try await makeFixture()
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

    func testDrawingTheSidebarDoesNotPublishAWaitingComparison() async throws {
        let fixture = try await makeFixture()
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

    func testRowsRebuiltWhileTextStreamsWaitUntilTheWindowComesToTheFrontOrTheTurnEnds() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let session = await viewModel.session(for: fixture.tabID)
        await AgentSessionActor.run { session.runState = .running }
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
        try await AsyncTestWait.waitUntil("running state reaches view model") {
            viewModel.runState == .running
        }
        try await drawRefreshesInFlight(updates)
        let redraws = Redraws(fixture.ui)

        func rebuild(with text: String) async {
            await AgentSessionActor.run {
                session.appendItem(.assistant(text, sequenceIndex: session.nextSequenceIndex))
            }
            await finishRebuild(of: fixture.tabID, in: viewModel, publishes: false)
            let store = viewModel.runtimeSessionStore
            await AgentSessionActor.run {
                store.presentation.derivedTranscriptChanged(session)
            }
        }

        // Occupy the timer slot without a deadline while the rebuilds cross actors.
        let heldTimer = Task<Void, Never> {}
        viewModel.uiRefreshTask?.cancel()
        viewModel.uiRefreshTask = heldTimer
        await rebuild(with: "First")
        await rebuild(with: "Second")
        XCTAssertEqual(viewModel.test_pendingUIRefreshScopes(for: fixture.tabID), [.full])
        XCTAssertEqual(viewModel.uiRefreshTask, heldTimer)
        updates.run()
        XCTAssertEqual(redraws.transcript, 0, "A display refresh alone doesn't draw streamed text")

        updates.showLatest()
        XCTAssertNil(viewModel.uiRefreshTask)
        try await AsyncTestWait.waitUntil("showLatest flushes latest streamed rows") {
            fixture.lastRowText == "Second" && redraws.transcript == 1
        }
        XCTAssertEqual(redraws.transcript, 1)
        XCTAssertEqual(fixture.lastRowText, "Second")

        await AgentSessionActor.run { session.runState = .completed }
        await rebuild(with: "Final")
        try await AsyncTestWait.waitUntil("final rows of completed turn publish") {
            fixture.lastRowText == "Final"
        }
        updates.run()
        XCTAssertEqual(fixture.lastRowText, "Final", "The last rows of a turn don't wait")
    }

    func testRefreshingNowCancelsAnOlderTimer() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        await viewModel.w25_testAppendStreamingAssistantDelta(tabID: fixture.tabID, delta: "Streaming", urgentUIRefresh: false)
        let timer = try XCTUnwrap(viewModel.uiRefreshTask, "precondition: streaming asked for a refresh")

        viewModel.flushPendingUIRefresh()

        XCTAssertTrue(timer.isCancelled, "It would refresh the next text early")
        XCTAssertNil(viewModel.uiRefreshTask)
    }

    // MARK: - What other code reads and does while the window is hidden

    func testNarrowRefreshInAHiddenWindowCopiesItsValuesAtOnce() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let usage = AgentContextUsage(modelContextWindow: 400_000, lastTotalTokens: 25000)

        let session = await viewModel.session(for: fixture.tabID)
        await AgentSessionActor.run { session.codexContextUsage = usage }
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true, scope: .runtimeMetrics)
        try await AsyncTestWait.waitUntil("hidden narrow refresh copies usage") {
            viewModel.contextUsage == usage
        }

        XCTAssertEqual(viewModel.contextUsage, usage)
        XCTAssertEqual(redraws.total, 0)
    }

    func testHiddenWindowKeepsTheValuesOtherCodeReadsCurrent() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let session = await viewModel.session(for: fixture.tabID)

        let store = viewModel.runtimeSessionStore
        await AgentSessionActor.run {
            store.observation.test_beforeBackgroundRebuild = {
                try? await Task.sleep(for: .seconds(60))
            }
        }
        defer {
            Task { @AgentSessionActor in
                store.observation.test_beforeBackgroundRebuild = nil
            }
        }
        let autoEditEnabled = await AgentSessionActor.run {
            session.selectedModelRaw = "changed-model"
            session.selectedReasoningEffortRaw = "high"
            session.autoEditEnabled.toggle()
            return session.autoEditEnabled
        }
        await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Not drawn yet")
        try await AsyncTestWait.waitUntil("hidden window copies non-transcript values") {
            viewModel.selectedModelRaw == "changed-model"
        }

        XCTAssertEqual(viewModel.selectedModelRaw, "changed-model")
        XCTAssertEqual(viewModel.selectedReasoningEffortRaw, "high")
        XCTAssertEqual(viewModel.autoEditEnabled, autoEditEnabled)
        XCTAssertEqual(fixture.ui.composer.props.selectedModelRaw, "changed-model")
        let newSession = await viewModel.session(for: UUID())
        let copiedModel = await AgentSessionActor.run { newSession.selectedModelRaw }
        XCTAssertEqual(copiedModel, "changed-model", "A new chat copies the current model")
        XCTAssertEqual(fixture.lastRowText, "Start", "Rebuilding the rows waits")
        await finishRebuild(of: fixture.tabID, in: viewModel, publishes: false)
        await AgentSessionActor.run { store.observation.test_beforeBackgroundRebuild = nil }
        await viewModel.test_drainScheduledDerivedTranscriptRefresh(tabID: fixture.tabID)
        XCTAssertEqual(redraws.total, 0)

        updates.setVisible(true)
        try await AsyncTestWait.waitUntil("shown window publishes waiting rows") {
            fixture.lastRowText == "Not drawn yet" && redraws.transcript == 1
        }
        XCTAssertEqual(fixture.lastRowText, "Not drawn yet")
        XCTAssertLessThanOrEqual(try XCTUnwrap(redraws.all.max()), 1)
    }

    func testApprovalInAHiddenWindowCanBeSeenAndAnsweredFromOutside() async throws {
        let fixture = try await makeFixture()
        let viewModel = fixture.viewModel
        let updates = fixture.ui.screenUpdates
        let window = makeWindow()
        updates.attach(to: window)
        updates.setVisible(false)
        defer { updates.attach(to: nil) }
        let redraws = Redraws(fixture.ui)
        let session = await viewModel.session(for: fixture.tabID)
        let approval = AgentApprovalRequest(
            requestID: .claudeControl("hidden-approval"), method: "permission", kind: .commandExecution,
            threadID: "thread", turnID: "turn", itemID: "item"
        )

        await AgentSessionActor.run {
            session.claudeController = CompactRecordingNativeController()
            session.enqueuePendingApproval(approval)
            session.runState = .waitingForApproval
        }
        viewModel.requestUIRefresh(tabID: fixture.tabID, urgent: true)
        try await AsyncTestWait.waitUntil("hidden window copies pending approval") {
            viewModel.pendingApproval == approval
        }

        XCTAssertEqual(viewModel.pendingApproval, approval)
        XCTAssertEqual(viewModel.runState, .waitingForApproval)
        XCTAssertEqual(fixture.ui.runInteraction.snapshot.pendingApproval, approval)
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(for: fixture.endpoint, includeLocation: false))
        let (pendingID, outcome, sessionPendingApproval, sessionRunState) = try await { @AgentSessionActor in
            let links = viewModel.test_linkExecution
            let pendingID = links.agentSessionLinkPendingInteraction(for: candidate).interaction?.id
            let outcome = try await links.agentSessionLinkRespondToPendingInteraction(
                for: candidate,
                request: .init(
                    interactionID: approval.id,
                    payload: AgentRunMCPToolService.parseResponsePayload(args: ["response": .string("accept")])
                ),
                authorize: { true }
            )
            return (pendingID, outcome, session.pendingApproval, session.runState)
        }()
        XCTAssertEqual(pendingID, approval.id)
        XCTAssertEqual(outcome, .submitted(kind: .approval, decision: "accept"))
        XCTAssertNil(sessionPendingApproval)
        try await AsyncTestWait.waitUntil("hidden window clears answered approval") {
            viewModel.pendingApproval == nil && viewModel.runState == sessionRunState
        }
        XCTAssertNil(viewModel.pendingApproval)
        XCTAssertEqual(viewModel.runState, sessionRunState)
        XCTAssertNil(fixture.ui.runInteraction.snapshot.pendingApproval)
        XCTAssertEqual(redraws.total, 0, "Nothing was drawn while the window was hidden")
    }

    func testMessageToAHiddenWindowUsesTheModelAnOverseerChose() async throws {
        let controller = ModelRecordingController()
        let fixture = try await makeFixture(claudeController: controller)
        let viewModel = fixture.viewModel
        let session = await viewModel.session(for: fixture.tabID)
        viewModel.test_setAgentSessionSaver { _, _, _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        }
        await routeClaudeRuns(in: fixture)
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
        let candidate = try XCTUnwrap(viewModel.agentSessionLinkCandidate(for: fixture.endpoint, includeLocation: false))
        let live = AgentSessionLinkSendLiveness(
            observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false
        )
        let change = await { @AgentSessionActor in
            await viewModel.test_linkExecution.agentSessionLinkPerformSetModel(
                to: candidate,
                modelID: AgentModelSelectionID(agentRaw: AgentProviderKind.claudeCode.rawValue, modelRaw: "hidden-window-model:high").rawValue,
                liveness: { live }, availability: { .init() }, reauthorize: { .committed }
            )
        }()
        guard case .accepted = change else { return XCTFail("The model change was refused: \(change)") }
        try await AsyncTestWait.waitUntil("overseer model change reaches hidden window view model") {
            viewModel.selectedModelRaw == "hidden-window-model:high"
        }
        XCTAssertEqual(viewModel.selectedModelRaw, "hidden-window-model:high")

        let (delivery, agentTask) = await { @AgentSessionActor in
            let delivery = await viewModel.test_linkExecution.agentSessionLinkPerformSend(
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
            return (delivery, session.agentTask)
        }()
        guard case .delivered = delivery else { return XCTFail("The message was refused: \(delivery)") }
        await agentTask?.value

        let models = await controller.models
        XCTAssertFalse(models.isEmpty, "The provider was never started")
        XCTAssertTrue(models.allSatisfy { $0?.hasPrefix("hidden-window-model") == true }, "\(models)")
        let selectedModelRaw = await AgentSessionActor.run { session.selectedModelRaw }
        XCTAssertEqual(selectedModelRaw, "hidden-window-model:high")
        await { @AgentSessionActor in
            await viewModel.test_execution?.cancelRun(
                tabID: fixture.tabID, session: session, completion: .terminalTeardownCompleted
            )
            session.saveDebounceTask?.cancel()
        }()
    }

    /// Stands in for the provider's own connection, which a run waits for before it starts.
    private func routeClaudeRuns(in fixture: Fixture) async {
        let viewModel = fixture.viewModel
        let endpoint = fixture.endpoint
        await viewModel.test_initializeRunService(
            connectionPolicyInstaller: { _, _, _, _, _, _, _, runID, _, _, _, _, _ in
                if let runID { await MCPRoutingWaiter.notifyRouted(runID: runID) }
            },
            expectedPIDPolicyArmer: { _ in true }
        )
        let connectionID = UUID()
        await AgentSessionActor.run {
            let links = viewModel.test_linkExecution
            links.test_agentSessionLinkAuthoritativeRunCatalogRouteToken = { runID, windowID, tabID in
                guard windowID == endpoint.windowID, tabID == endpoint.tabID else { return nil }
                return .init(
                    runID: runID, observerEndpoint: endpoint, connectionID: connectionID,
                    routingAuthorityGeneration: 1, connectionLifecycleGeneration: 1
                )
            }
            links.test_agentSessionLinkCurrentRunCatalogRouteToken = { token, tabID in
                token.connectionID == connectionID && tabID == endpoint.tabID
            }
        }
    }

    /// The chat's own window is hidden throughout. One reader's window is visible, the other's hidden.
    func testReadersOfAHiddenChatGetNewTextAndBuildItOnceWhenShown() async throws {
        let fixture = try await makeFixture()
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
        let session = await viewModel.session(for: fixture.tabID)
        await AgentSessionActor.run { session.runState = .running }
        let ownerRedraws = Redraws(fixture.ui)
        let writerIdentity = try await runtimeWriterIdentity(of: fixture)
        // The hidden reader subscribes first, so it would also be the first to build.
        let hidden = AgentRunningSessionTranscript(writerIdentity: writerIdentity, title: "Hidden", screenUpdates: hiddenUpdates)
        let visible = AgentRunningSessionTranscript(writerIdentity: writerIdentity, title: "Visible", screenUpdates: visibleUpdates)
        try await AsyncTestWait.waitUntil("initial running-session snapshots load") {
            hidden.snapshot?.workingRows.last?.text == "Start"
                && visible.snapshot?.workingRows.last?.text == "Start"
        }
        // Flush initial load's queued signal before counting subsequent redraws.
        hiddenUpdates.run()
        var redraws = 0
        let observation = hidden.objectWillChange.sink { redraws += 1 }
        defer { observation.cancel() }

        for text in ["First", "Second"] {
            await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: text)
            try await AsyncTestWait.waitUntil("\(text) reaches the visible window") {
                visible.snapshot?.workingRows.last?.text == text
            }
        }
        XCTAssertEqual(ownerRedraws.total, 0, "The chat's own window stayed hidden")
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Start", "Rows aren't built for a hidden window")
        XCTAssertEqual(redraws, 0)

        hiddenUpdates.setVisible(true)
        try await AsyncTestWait.waitUntil("hidden reader builds Second once shown") {
            hidden.snapshot?.workingRows.last?.text == "Second" && redraws == 1
        }
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Second")
        XCTAssertEqual(redraws, 1)

        hiddenUpdates.setVisible(false)
        hiddenUpdates.setVisible(true)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(redraws, 1, "Showing it again with nothing new draws nothing")

        hiddenUpdates.setVisible(false)
        await viewModel.w25_testAppendMockTranscriptMessage(tabID: fixture.tabID, role: .user, text: "Third")
        try await AsyncTestWait.waitUntil("Third reaches the visible window") {
            visible.snapshot?.workingRows.last?.text == "Third"
        }
        XCTAssertEqual(redraws, 1)
        hiddenUpdates.setVisible(true)
        try await AsyncTestWait.waitUntil("hidden reader builds Third once shown") {
            hidden.snapshot?.workingRows.last?.text == "Third" && redraws == 2
        }
        XCTAssertEqual(hidden.snapshot?.workingRows.last?.text, "Third")
        XCTAssertEqual(redraws, 2)
    }

    func testEditingAnAnswerInAReadOnlyChatRedrawsOnceAndAtOnce() async throws {
        let fixture = try await makeFixture()
        var pending = AgentAskUserPendingState(interaction: AgentAskUserInteraction(
            questions: [AgentAskUserQuestion(id: "q", question: "Proceed?", options: [], allowsCustom: true)]
        ))
        let session = await fixture.viewModel.session(for: fixture.tabID)
        let initialPending = pending
        await AgentSessionActor.run { session.pendingAskUser = initialPending }
        let updates = AgentWindowScreenUpdates()
        let window = makeWindow()
        updates.attach(to: window)
        defer { updates.attach(to: nil) }
        let writerIdentity = try await runtimeWriterIdentity(of: fixture)
        let transcript = AgentRunningSessionTranscript(
            writerIdentity: writerIdentity, title: "Read only", screenUpdates: updates
        )
        try await AsyncTestWait.waitUntil("Read-only transcript initial snapshot loads") {
            transcript.snapshot != nil
        }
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

    private func runtimeWriterIdentity(of fixture: Fixture) async throws -> AgentSessionRuntimeStore.WriterIdentity {
        let store = fixture.viewModel.runtimeSessionStore
        return try await AgentSessionActor.run {
            let resolved = store.resolveWriter(
                workspaceID: fixture.endpoint.workspaceID, sessionID: fixture.endpoint.sessionID
            )
            guard case let .unique(writer) = resolved else {
                return try XCTUnwrap(nil, "Expected one writer, got \(resolved)")
            }
            return writer.identity
        }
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
