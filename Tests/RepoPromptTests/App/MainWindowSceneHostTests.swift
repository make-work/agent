import AppKit
import Combine
import RepoPromptAgentRuntime
@testable import RepoPromptApp
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptWorkspaceContext
import SwiftUI
import XCTest

/// Exercise the real production factory without putting a test window in the Dock.
@MainActor
final class AgentDetailTestWindow: NSWindow {
    var mini = true
    var key = false
    var shown = false
    private(set) var fronts = 0
    private(set) var restores = 0
    override var isMiniaturized: Bool {
        mini
    }

    override var isKeyWindow: Bool {
        key
    }

    override var isVisible: Bool {
        shown
    }

    func setVisibleForTesting(_ visible: Bool) {
        willChangeValue(forKey: #keyPath(NSWindow.isVisible))
        shown = visible
        didChangeValue(forKey: #keyPath(NSWindow.isVisible))
    }

    override func deminiaturize(_ sender: Any?) {
        restores += 1
        mini = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: self)
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        fronts += 1
        key = true
        delegate?.windowDidBecomeKey?(Notification(name: NSWindow.didBecomeKeyNotification, object: self))
    }
}

extension XCTestCase {
    /// Factory-created states have a domain client. Freeze its projection and seed
    /// accepted membership too, so URL/Spotlight exercise the live target path.
    @MainActor
    func seedAgentDetailWorkspace(_ model: WorkspaceModel, in state: WindowState) async {
        await state.joinDomainWorkspaceBridgeForTesting()
        let manager = state.workspaceManager
        manager.workspaces = [model]
        manager.acceptedCatalogMembership = ([model.id], [])
        manager.incrementDomainCatalogReconciliationGeneration()
        manager.setRequiresFullCatalogReconciliation(false)
        manager.setActiveWorkspaceID(model.id)
        state.promptManager.loadComposeTabsFromWorkspace(model, syncPromptText: true)
        manager.completeInitialization()
    }

    @MainActor
    func agentDetailScene(
        in owner: WindowStatesManager, enabled: Bool = true,
        configure: (MainWindowSceneHost, AgentDetailTestWindow) -> Void = { _, _ in }
    ) throws -> (host: MainWindowSceneHost, state: WindowState, window: AgentDetailTestWindow) {
        _ = NSApplication.shared
        let key = UUID()
        let host = WindowContentView.makeSceneHost(
            sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner,
            defersMinimizedAgentDetail: enabled
        )
        let window = AgentDetailTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
            styleMask: [.titled, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        let autoStart = GlobalSettingsStore.shared.mcpAutoStart()
        GlobalSettingsStore.shared.setMCPAutoStart(false, commit: false)
        defer { GlobalSettingsStore.shared.setMCPAutoStart(autoStart, commit: false) }
        configure(host, window)
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        addTeardownBlock { @MainActor in
            host.terminate()
            window.contentView = nil
            host.attachWindow(nil)
            guard let state = host.state, owner.window(withID: host.windowID) === state else { return }
            owner.unregisterWindowState(state)
            await state.tearDown()
        }
        return try (host, XCTUnwrap(host.presented), window)
    }
}

@MainActor
final class MainWindowSceneHostTests: XCTestCase {
    private func manager() -> WindowStatesManager {
        WindowStatesManager.makeForTesting(
            windowSessionFileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
    }

    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        return NSWindow(contentRect: .zero, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
    }

    func testResolutionPublishesOnceAndRetainsPresentationAcrossDetach() async throws {
        let owner = manager()
        let key = UUID()
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        let proxy = window.delegate
        XCTAssertEqual(owner.sceneHosts.map(\.windowID), [host.windowID])
        XCTAssertTrue(owner.allWindows.isEmpty)
        XCTAssertNil(host.state)
        host.receiveScene(.constant(key), attached: true)
        let state = try XCTUnwrap(host.presented)
        XCTAssertEqual(state.windowID, host.windowID)
        XCTAssertEqual(state.sceneID, key)
        XCTAssertTrue(window.delegate === proxy)
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        XCTAssertTrue(host.presented === state)
        XCTAssertEqual(owner.allWindows.map(\.windowID), [host.windowID])
        owner.setTerminatingForTesting(true)
        window.delegate = nil
        host.attachWindow(nil)
        owner.unregisterWindowState(state)
        await state.tearDown()
    }

    private final class CloseDelegate: NSObject, NSWindowDelegate {
        var onApproval: () -> Void = {}

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            onApproval()
            return true
        }
    }

    func testMaterializedReattachmentRejectsForwardedAndStaleCloseCallbacks() async throws {
        let owner = manager()
        let entry = rows(1, visible: 1)[0]
        let key = entry.sceneID
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let old = makeWindow()
        let replacement = makeWindow()
        let original = CloseDelegate()
        let next = CloseDelegate()
        old.delegate = original
        replacement.delegate = next
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        host.attachWindow(old)
        host.receiveScene(.constant(key), attached: true)
        owner.restoreCoordinator.finishLoading(entries: [entry])
        let state = try XCTUnwrap(host.state)
        let proxy = try XCTUnwrap(old.delegate as? InterceptingWindowDelegateProxy)
        state.closeCoordinator.enqueueAuthorization(.init(source: .system, bypassConfirmation: true, bypassBackgroundPreservation: true))
        original.onApproval = { host.attachWindow(replacement) }
        XCTAssertFalse(proxy.windowShouldClose(old))
        XCTAssertTrue(old.delegate === original)
        XCTAssertTrue(replacement.delegate === proxy)
        XCTAssertFalse(state.isClosing)

        next.onApproval = { XCTFail("Stale close reached the replacement delegate") }
        XCTAssertFalse(proxy.windowShouldClose(old))
        proxy.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: old))
        XCTAssertFalse(state.isClosing)
        XCTAssertTrue(state.nsWindow === replacement)
        XCTAssertTrue(owner.allWindows.first === state)
        XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), [key])
        host.attachWindow(nil)
        XCTAssertTrue(replacement.delegate === next)
        await tearDown(owner, windows: [old, replacement])
    }

    func testStaleCloseAfterReattachmentKeepsShellRegistered() throws {
        let owner = manager()
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        defer { owner.restoreCoordinator.cancelForTermination() }
        let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let old = makeWindow()
        let replacement = makeWindow()
        host.attachWindow(old)
        let delegate = try XCTUnwrap(old.delegate)
        host.attachWindow(replacement)
        delegate.windowWillClose?(Notification(name: NSWindow.willCloseNotification, object: old))
        XCTAssertFalse(host.isClosing)
        XCTAssertTrue(host.nsWindow === replacement)
        XCTAssertTrue(owner.sceneHosts.first === host)
        old.delegate = nil
        replacement.delegate = nil
        host.closeShell()
    }

    func testQueuedURLCanOpenAfterLastSceneClosesBeforeEagerDispatchReturns() async throws {
        let owner = manager()
        let coordinator = owner.restoreCoordinator
        let entry = rows(1, visible: 1)[0]
        let key = entry.sceneID
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        coordinator.beginLoading(awaitNativeRestoration: true)
        defer { coordinator.cancelForTermination() }
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        var finish: (@MainActor () -> Void)?
        coordinator.applyEntry = { _, _, _, completion in finish = completion }
        coordinator.finishLoading(entries: [entry])
        let state = try XCTUnwrap(host.state)
        let complete = try XCTUnwrap(finish)
        let admitted = await coordinator.acquireDispatch(windowID: state.windowID)
        XCTAssertTrue(admitted)
        XCTAssertTrue(coordinator.hasEagerDispatch)

        owner.unregisterWindowState(state)
        XCTAssertEqual(owner.routingSceneCount, 0)
        let opener = AppWindowOpener(commandCenter: CommandCenterWindowOpener(isEnabled: { true }))
        var requests: [UUID] = []
        opener.install { requests.append($0) }
        owner.pendingURLs = try [XCTUnwrap(URL(string: "repoprompt://open"))]
        opener.requestWindowForQueuedURLs(in: owner)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(opener.claimPendingIntent(for: requests.first), .empty)

        complete()
        coordinator.releaseDispatch(windowID: state.windowID)
        host.attachWindow(nil)
        await state.tearDown()
    }

    func testCloseDuringLoadingFencesDeferredAttachWithoutComposition() {
        let owner = manager()
        owner.restoreCoordinator.beginLoading(awaitNativeRestoration: true)
        let host = MainWindowSceneHost(sceneSample: .init(initial: nil, stateInitial: nil), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        host.receiveScene(.constant(nil), attached: true)
        host.closeShell()
        host.attachWindow(nil)
        host.attachWindow(window)
        host.receiveScene(.constant(UUID()), attached: true)
        XCTAssertNil(host.nsWindow)
        XCTAssertNil(host.state)
        XCTAssertTrue(owner.sceneHosts.isEmpty)
        owner.restoreCoordinator.cancelForTermination()
    }

    private func rows(_ count: Int, visible: Int) -> [WindowSessionEntry] {
        (0 ..< count).map { index in
            var entry = WindowSessionEntry(
                windowKind: .standard, workspaceID: UUID(), workspaceName: "Saved \(index)",
                isEphemeral: false, primaryRepoPath: nil, lastFocused: index == 0,
                workspaceInstanceNumber: 1, mcpToolsEnabled: false, isMiniaturized: index >= visible
            )
            entry.sceneID = UUID()
            return entry
        }
    }

    private func restore(_ entries: [WindowSessionEntry], owner: WindowStatesManager) -> [NSWindow] {
        let coordinator = owner.restoreCoordinator
        coordinator.beginLoading(awaitNativeRestoration: true)
        let windows = entries.map { entry in
            let key = entry.sceneID
            let host = MainWindowSceneHost(
                sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner, allowsDormancy: true
            )
            let window = makeWindow()
            host.attachWindow(window)
            host.receiveScene(.constant(key), attached: true)
            return window
        }
        XCTAssertTrue(owner.allWindows.isEmpty)
        coordinator.finishLoading(entries: entries)
        coordinator.nativeRestorationFinished()
        return windows
    }

    private func tearDown(_ owner: WindowStatesManager, windows: [NSWindow]) async {
        owner.restoreCoordinator.cancelForTermination()
        owner.setTerminatingForTesting(true)
        for window in windows {
            window.delegate = nil
        }
        for host in owner.sceneHosts {
            host.terminate()
            host.attachWindow(nil)
            if let state = host.state {
                owner.unregisterWindowState(state)
                await state.tearDown()
            }
        }
    }

    private final class SampleWindow: NSWindow {
        var mini = false
        override var isMiniaturized: Bool {
            mini
        }
    }

    func testLifecycleSamplesNativeStateBeforePublicationAndAgainOnSettlement() async throws {
        let owner = manager()
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let key = UUID()
        let host = WindowContentView.makeSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = SampleWindow(contentRect: .zero, styleMask: [.titled, .miniaturizable], backing: .buffered, defer: true)
        host.attachWindow(window)
        let publication = host.$presented.compactMap(\.self).sink { state in
            XCTAssertEqual(log.events("present").first?["window"], state.windowID)
            window.mini = true
        }
        host.receiveScene(.constant(key), attached: true)
        publication.cancel()
        let state = try XCTUnwrap(host.presented)
        let first = try XCTUnwrap(log.events("present").first)
        XCTAssertEqual(first["mini"], 0)
        XCTAssertEqual(first["bound"], 1)
        XCTAssertEqual(first["pending"], 0)
        host.attachWindow(window)
        XCTAssertTrue(log.events("reattach").isEmpty)
        state.pendingRestorePlacement = .init(isMiniaturized: false)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertEqual(log.events("miniaturized").first?["pending"], 1)
        XCTAssertEqual(log.events("miniaturized").first?["mini"], 1)
        state.pendingRestorePlacement = nil
        owner.restoreCoordinator.disable()
        XCTAssertEqual(log.events("settled").first?["mini"], 1)
        XCTAssertEqual(log.events("settled").first?["pending"], 0)
        let replacement = makeWindow()
        host.attachWindow(replacement)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertEqual(log.events("miniaturized").count, 1)
        XCTAssertEqual(log.events("present").count, 1)
        XCTAssertEqual(log.events("reattach").last?["mini"], 0)
        XCTAssertTrue(host.readyState === state && host.presented === state)
        XCTAssertEqual(host.materializationCount, 1)
        host.attachWindow(nil)
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: replacement)
        XCTAssertEqual(log.events("miniaturized").count, 1)
        XCTAssertEqual(log.events("reattach").count, 1)
        let direct = MainWindowSceneHost(state: state)
        let detached = try XCTUnwrap(log.events("present").last)
        XCTAssertEqual(detached["bound"], 0)
        XCTAssertNil(detached["mini"])
        XCTAssertTrue(direct.presented === state)
        direct.terminate()
        await tearDown(owner, windows: [window, replacement])
    }

    func testHostedWitnessTracksNativeLifetimeNotValueUpdatesOrWindowDetachment() async throws {
        let owner = manager()
        let key = UUID()
        let host = WindowContentView.makeSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
        let window = makeWindow()
        host.attachWindow(window)
        host.receiveScene(.constant(key), attached: true)
        let state = try XCTUnwrap(host.presented)
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        @MainActor @ViewBuilder
        func fixture(_ mounted: Bool, color: Color) -> some View {
            if mounted { color.tracingAgentColumn(.detail, in: state) }
        }
        let view = NSHostingView(rootView: fixture(true, color: .blue))
        window.setContentSize(NSSize(width: 300, height: 200))
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let mount = try XCTUnwrap(log.events("created").first?["mount"])
        XCTAssertEqual(log.events("attached").first?["mount"], mount)
        view.rootView = fixture(true, color: .green)
        view.layoutSubtreeIfNeeded()
        window.contentView = nil
        XCTAssertTrue(log.events("dismantled").isEmpty)
        window.contentView = view
        view.rootView = fixture(false, color: .green)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(log.events("created").count, 1)
        XCTAssertEqual(log.events("dismantled").compactMap { $0["mount"] }, [mount])
        XCTAssertTrue(host.presented === state)
        window.contentView = nil
        await tearDown(owner, windows: [window])
    }

    func testFirstPresentationCensusUsesSameNativePolicyWithSwitchOffAndOn() throws {
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let owner = manager()
        for enabled in [false, true] {
            var publication: AnyCancellable?
            var decision: Bool?
            let scene = try agentDetailScene(in: owner, enabled: enabled) { host, _ in
                publication = host.$presented.compactMap(\.self).sink { [weak host] _ in
                    decision = host?.isAgentDetailDeferred
                }
            }
            publication?.cancel()
            XCTAssertEqual(decision, enabled)
            let fields = try XCTUnwrap(log.events("present").last)
            XCTAssertEqual(fields["eligible"], 1)
            XCTAssertEqual(fields["deferred"], enabled ? 1 : 0)
            XCTAssertFalse(scene.host.allowsDormancy)
            XCTAssertTrue(scene.host.readyState === scene.state && scene.host.state === scene.state)
            XCTAssertTrue(owner.window(withID: scene.host.windowID) === scene.state)
            let direct = MainWindowSceneHost(state: scene.state)
            XCTAssertFalse(direct.isAgentDetailDeferred)
            direct.terminate()
        }
        XCTAssertTrue(owner.dormantHosts.isEmpty)
        let late = try agentDetailScene(in: owner) { _, window in window.mini = false }
        late.window.mini = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: late.window)
        XCTAssertFalse(late.host.isAgentDetailDeferred)
        XCTAssertEqual(log.events("present").last?["eligible"], 0)
        XCTAssertFalse(try agentDetailScene(in: owner) { _, window in window.key = true }.host.isAgentDetailDeferred)
        XCTAssertFalse(try agentDetailScene(in: owner) { _, window in window.shown = true }.host.isAgentDetailDeferred)
        XCTAssertFalse(try agentDetailScene(in: owner) { host, _ in
            host.pendingRestorePlacement = .init(isMiniaturized: true)
        }.host.isAgentDetailDeferred)
        XCTAssertFalse(try agentDetailScene(in: owner) { host, _ in host.sceneInteracted = true }.host.isAgentDetailDeferred)
    }

    func testOnlyPositiveTargetDemandEndsDeferralEvenWithoutPresentationSampling() async throws {
        let owner = manager()
        let scene = try agentDetailScene(in: owner)
        let other = try agentDetailScene(in: owner)
        scene.state.removePresentationVisibilityObservers()
        scene.state.pendingPresentationVisibilityTask?.cancel()
        let passive = await scene.host.wake(reveal: false)
        let denied = await scene.host.wake(reveal: true, authorized: { false })
        XCTAssertTrue(passive === scene.state)
        XCTAssertNil(denied)
        let center = NotificationCenter.default
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: scene.window)
        let proxy = try XCTUnwrap(scene.window.delegate as? InterceptingWindowDelegateProxy)
        proxy.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: other.window))
        XCTAssertTrue(scene.host.isAgentDetailDeferred)
        scene.window.setVisibleForTesting(true)
        XCTAssertFalse(scene.host.isAgentDetailDeferred)
        XCTAssertTrue(other.host.isAgentDetailDeferred)
        center.post(name: NSWindow.didBecomeMainNotification, object: other.window)
        XCTAssertFalse(other.host.isAgentDetailDeferred)
        let key = try agentDetailScene(in: owner)
        XCTAssertTrue(key.host.isAgentDetailDeferred)
        key.window.makeKeyAndOrderFront(nil)
        XCTAssertFalse(key.host.isAgentDetailDeferred)
        let replaced = try agentDetailScene(in: owner)
        XCTAssertTrue(replaced.host.isAgentDetailDeferred)
        replaced.window.delegate = nil
        XCTAssertFalse(replaced.host.isAgentDetailDeferred)
    }

    func testMembershipAndReplacementRetireOnlyTheOldDecisionAndCloseNeverMounts() throws {
        let owner = manager()
        let existing = makeWindow()
        let grouped = try agentDetailScene(in: owner) { _, window in
            window.addTabbedWindow(existing, ordered: .above)
        }
        XCTAssertGreaterThan(grouped.window.tabGroup?.windows.count ?? 0, 1)
        XCTAssertFalse(grouped.host.isAgentDetailDeferred)
        grouped.window.tabGroup?.removeWindow(existing)
        let scene = try agentDetailScene(in: owner)
        let sibling = makeWindow()
        XCTAssertTrue(scene.host.isAgentDetailDeferred)
        scene.window.addTabbedWindow(sibling, ordered: .above)
        XCTAssertFalse(scene.host.isAgentDetailDeferred)
        scene.window.tabGroup?.removeWindow(sibling)
        XCTAssertFalse(scene.host.isAgentDetailDeferred)

        for detach in [true, false] {
            let prior = try agentDetailScene(in: owner)
            let proxy = try XCTUnwrap(prior.window.delegate as? InterceptingWindowDelegateProxy)
            let replacement = makeWindow()
            XCTAssertTrue(prior.host.isAgentDetailDeferred)
            if detach { prior.host.attachWindow(nil) }
            prior.host.attachWindow(replacement)
            XCTAssertFalse(prior.host.isAgentDetailDeferred)
            let close = Notification(name: NSWindow.willCloseNotification, object: prior.window)
            if detach { proxy.windowWillClose(close) }
            prior.window.deminiaturize(nil)
            prior.window.willChangeValue(forKey: #keyPath(NSWindow.tabbedWindows))
            prior.window.didChangeValue(forKey: #keyPath(NSWindow.tabbedWindows))
            if !detach { proxy.windowWillClose(close) }
            XCTAssertTrue(prior.state.nsWindow === replacement && prior.host.presented === prior.state)
            XCTAssertFalse(prior.state.isClosing)
            XCTAssertEqual(prior.host.materializationCount, 1)
            prior.host.attachWindow(nil)
        }
        let closing = try agentDetailScene(in: owner)
        closing.state.beginClose()
        closing.window.deminiaturize(nil)
        closing.host.attachWindow(nil)
        XCTAssertTrue(closing.host.isAgentDetailDeferred)
        let interrupted = try agentDetailScene(in: owner)
        owner.setTerminatingForTesting(true)
        interrupted.host.requestAgentDetail()
        XCTAssertTrue(interrupted.host.isAgentDetailDeferred)
        owner.setTerminatingForTesting(false)
        interrupted.window.deminiaturize(nil)
        XCTAssertFalse(interrupted.host.isAgentDetailDeferred)
        let quitting = try agentDetailScene(in: owner)
        owner.setTerminatingForTesting(true)
        quitting.host.terminate()
        quitting.window.makeKeyAndOrderFront(nil)
        quitting.window.deminiaturize(nil)
        quitting.host.attachWindow(nil)
        XCTAssertTrue(quitting.host.isAgentDetailDeferred)
    }

    private struct HostedAgent: View {
        @ObservedObject var host: MainWindowSceneHost

        var body: some View {
            if let state = host.presented {
                AgentModeView(windowState: state, agentModeVM: state.agentModeViewModel, promptManager: state.promptManager)
                    .environmentObject(state)
                    .agentDetailPresentation(in: host)
            }
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    private func open(_ workspace: WorkspaceModel, tabID: UUID, in state: WindowState) async throws {
        let manager = state.workspaceManager
        await manager.awaitInitialized()
        try await AsyncTestWait.waitUntil("Workspace projected") { manager.workspace(withID: workspace.id) != nil }
        _ = await manager.requestWorkspaceSwitch(to: workspace, silent: true)
        let adopted = await state.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: workspace.id)
        XCTAssertTrue(adopted)
        if state.promptManager.activeComposeTabID != tabID {
            await state.promptManager.switchComposeTab(tabID, focusIntent: .preservesLiveText)
        }
        XCTAssertEqual(state.promptManager.activeComposeTabID, tabID)
    }

    func testRealAgentSplitKeepsSidebarAndBuildsCurrentDraftSelectionAndQuestionOnlyOnce() async throws {
        let tab = ComposeTabState(name: "Current")
        let model = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await verifyRealAgentSplit(in: workspace, tab: tab)
        }
    }

    private func verifyRealAgentSplit(in model: WorkspaceModel, tab: ComposeTabState) async throws {
        let owner = manager()
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let (host, state, window) = try agentDetailScene(in: owner)
        let vm = state.agentModeViewModel
        let workspace = state.workspaceManager
        try await open(model, tabID: tab.id, in: state)
        let view = NSHostingView(rootView: Optional(HostedAgent(host: host)))
        window.contentView = view
        defer { window.contentView = nil }
        try await AsyncTestWait.waitUntil("Real Agent sidebar mounted") {
            view.layoutSubtreeIfNeeded()
            return vm.isAgentModeActive && !log.events("created").isEmpty
        }
        let split = try XCTUnwrap(descendants(view).first { $0 is NSSplitView })
        let sidebar = try XCTUnwrap(log.events("created").first?["mount"])
        let runtime = vm.runtimeHost
        let server = state.mcpServer
        let session = await vm.ensureSessionReady(tabID: tab.id, expectedWorkspaceID: model.id)
        XCTAssertTrue(vm.sessions[tab.id] === session)
        vm.storeDraftText(for: tab.id, "old")
        vm.storeDraftText(for: tab.id, "current draft 🪴")
        let selection = StoredSelection(selectedPaths: ["/fixture/current.swift"])
        let identity = try XCTUnwrap(state.selectionCoordinator.activeSelectionIdentity())
        let stored = await state.selectionCoordinator.persistSelection(
            selection, for: identity, source: .mcpTabContext, mirrorToUIIfActive: false
        )
        XCTAssertEqual(stored, selection)
        let questionID = UUID()
        session.pendingAskUser = AgentAskUserPendingState(interaction: AgentAskUserInteraction(
            id: questionID, questions: [AgentAskUserQuestion(id: "q", question: "Proceed?", options: [], allowsCustom: true)]
        ))
        vm.notificationAttention.revealRequests.send(tab.id)
        state.promptManager.requestUserComposerActivation(tabID: UUID())
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.isAgentDetailDeferred)
        XCTAssertEqual(log.events("created").compactMap { $0["branch"] }, [AgentColumnWitness.Branch.sidebar.rawValue])
        var focus: [UUID] = []
        let token = vm.ui.runInteraction.$pendingCardFocusRequest.compactMap { $0?.tabID }.sink { focus.append($0) }
        defer { token.cancel() }
        state.promptManager.requestUserComposerActivation(tabID: tab.id)
        XCTAssertFalse(host.isAgentDetailDeferred)
        let request = try XCTUnwrap(log.events("detailRequested").first?["uptime_ns"])
        func draftEditor() -> NSTextView? {
            descendants(view).compactMap { $0 as? NSTextView }.first { $0.string == "current draft 🪴" }
        }
        try await AsyncTestWait.waitUntil("First composer restored current draft and routed question focus") {
            view.layoutSubtreeIfNeeded()
            return draftEditor() != nil && !focus.isEmpty
        }
        let editor = try XCTUnwrap(draftEditor())
        XCTAssertEqual(focus, [tab.id])
        XCTAssertEqual(vm.ui.runInteraction.snapshot.pendingAskUser?.interaction.id, questionID)
        XCTAssertEqual(state.selectionCoordinator.selectionSnapshot(for: identity, flushPendingUIIfActive: false)?.selection, selection)
        XCTAssertEqual(vm.draftRuntime.text(for: tab.id), editor.string)
        window.deminiaturize(nil)
        window.mini = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        host.attachWindow(window)
        _ = await host.wake(reveal: true)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(vm.isAgentModeActive && vm.runtimeHost === runtime && vm.sessions[tab.id] === session)
        XCTAssertTrue(state.mcpServer === server && state.workspaceManager === workspace)
        XCTAssertTrue(host.readyState === state && host.presented === state && host.state === state)
        XCTAssertTrue(descendants(view).contains { $0 === split })
        XCTAssertTrue(draftEditor() === editor)
        XCTAssertEqual(host.materializationCount, 1)
        XCTAssertEqual(log.events("detailRequested").count, 1)
        let created = log.events("created")
        XCTAssertEqual(created.first?["mount"], sidebar)
        XCTAssertEqual(created.compactMap { $0["branch"] }, [AgentColumnWitness.Branch.sidebar.rawValue, AgentColumnWitness.Branch.detail.rawValue])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(created.last?["uptime_ns"]), request)
        XCTAssertTrue(log.events("dismantled").isEmpty)
        XCTAssertFalse(host.isAgentDetailDeferred)
        view.rootView = nil
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(log.events("dismantled").compactMap { $0["mount"] }.sorted(), created.compactMap { $0["mount"] }.sorted())
    }

    func testDeferredReaderBuildsLatestProjectionWithoutAcquiringWriter() async throws {
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Shared", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Reader", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            _ = try await AgentSessionDataService.shared.saveAgentSession(
                .init(
                    id: sessionID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name,
                    items: [AgentChatItemPersist(from: .user("Saved", sequenceIndex: 0))], agentKind: "openCode"
                ), for: workspace
            )
            let owner = manager()
            let writer = try agentDetailScene(in: owner)
            try await open(workspace, tabID: tab.id, in: writer.state)
            let source = writer.state.agentModeViewModel
            let session = await source.ensureSessionReady(tabID: tab.id)
            XCTAssertEqual(session.activeAgentSessionID, sessionID)
            let reader = try agentDetailScene(in: owner)
            try await open(workspace, tabID: tab.id, in: reader.state)
            let vm = reader.state.agentModeViewModel
            let log = StartupPhaseLogTests.Recorder(ticks: [1])
            log.installLifecycleTrace()
            defer { log.resetLifecycleTrace() }
            let view = NSHostingView(rootView: HostedAgent(host: reader.host))
            reader.window.contentView = view
            let store = vm.ui.sharedSession
            try await AsyncTestWait.waitUntil("Replica follows canonical writer") {
                view.layoutSubtreeIfNeeded()
                return vm.isAgentModeActive && store.current?.tabID == tab.id && !log.events("created").isEmpty
            }
            let projection = try XCTUnwrap(store.current)
            projection.draft.text = "reader draft"
            func branches() -> [Int] {
                log.events("created").compactMap { $0["branch"] }
            }
            typealias Branch = AgentColumnWitness.Branch
            for transcript in [nil, projection.transcript, nil] {
                store.readOnly = (tab.id, transcript)
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(branches(), [Branch.sidebar.rawValue])
            }
            store.readOnly = nil
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(branches(), [Branch.sidebar.rawValue])
            XCTAssertTrue(reader.host.isAgentDetailDeferred)
            reader.window.deminiaturize(nil)
            try await AsyncTestWait.waitUntil("Shared detail built") {
                view.layoutSubtreeIfNeeded()
                return branches().contains(Branch.sharedReader.rawValue)
            }
            XCTAssertEqual(branches(), [Branch.sidebar.rawValue, Branch.sharedReader.rawValue])
            XCTAssertTrue(store.current === projection && projection.isCurrent())
            XCTAssertEqual(projection.draft.text, "reader draft")
            store.readOnly = (tab.id, projection.transcript)
            try await AsyncTestWait.waitUntil("Read-only takes precedence over shared") {
                view.layoutSubtreeIfNeeded()
                return branches().last == Branch.reader.rawValue
            }
            store.readOnly = (tab.id, nil)
            try await AsyncTestWait.waitUntil("Unavailable reader stays nonwritable") {
                view.layoutSubtreeIfNeeded()
                return branches().last == Branch.unavailable.rawValue
            }
            XCTAssertFalse(branches().contains(Branch.detail.rawValue))
            XCTAssertNil(vm.sessions[tab.id])
            XCTAssertTrue(source.sessions[tab.id] === session && writer.host.isAgentDetailDeferred)
            reader.window.contentView = nil
            let hosts = [source.runtimeHost, vm.runtimeHost]
            await tearDown(owner, windows: [reader.window, writer.window])
            for host in hosts where !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }
    }

    func testMissingEnvironmentBuildsUnavailableDetailEvenForDeferredOwner() async throws {
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let scene = try agentDetailScene(in: manager())
        let state = scene.state
        let tab = ComposeTabState(name: "Unavailable")
        let model = WorkspaceModel(name: "Reader", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        await seedAgentDetailWorkspace(model, in: state)
        let vm = state.agentModeViewModel
        let view = NSHostingView(rootView: AgentModeView(
            windowState: state, agentModeVM: vm, promptManager: state.promptManager
        ).environmentObject(state))
        scene.window.contentView = view
        defer { scene.window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        vm.ui.sharedSession.readOnly = (tab.id, nil)
        try await AsyncTestWait.waitUntil("Missing environment defaults to mounted") {
            view.layoutSubtreeIfNeeded()
            return log.events("created").contains { $0["branch"] == AgentColumnWitness.Branch.unavailable.rawValue }
        }
        XCTAssertTrue(scene.host.isAgentDetailDeferred)
    }

    func testWindowContentViewEagerlyRestoresMinimizedScenesWithMCPDisabled() async {
        // Exercise both an entirely minimized launch and a minimized sibling of a visible window.
        for visible in [0, 1] {
            let owner = manager()
            let entries = rows(2, visible: visible)
            let coordinator = owner.restoreCoordinator
            coordinator.beginLoading(awaitNativeRestoration: true)
            let hosts = entries.map { entry in
                WindowContentView.makeSceneHost(
                    sceneSample: .init(initial: entry.sceneID, stateInitial: entry.sceneID),
                    windowStatesManager: owner, defersMinimizedAgentDetail: true
                )
            }
            let windows = hosts.map { _ in makeWindow() }
            for (index, host) in hosts.enumerated() {
                host.attachWindow(windows[index])
                host.receiveScene(.constant(entries[index].sceneID), attached: true)
            }
            XCTAssertTrue(owner.allWindows.isEmpty)

            // Seed a conflicting request before acceptance so the saved opt-out must actively
            // disable it. This avoids changing global settings or starting a real server.
            let disabled = expectation(description: "Saved preference overrides the initial MCP request")
            let apply = coordinator.applyEntry
            var observation: AnyCancellable?
            coordinator.applyEntry = { [weak owner] id, entry, index, completion in
                if entry.sceneID == entries.last?.sceneID, let server = owner?.window(withID: id)?.mcpServer {
                    server.windowToolsRequested = true
                    observation = server.windowToolsRequestSubject
                        .first(where: { !$0 })
                        .sink { _ in disabled.fulfill() }
                }
                apply?(id, entry, index, completion)
            }
            coordinator.finishLoading(entries: entries)
            coordinator.nativeRestorationFinished()
            coordinator.applyEntry = apply

            // Every saved scene must already be live before a Dock reveal.
            XCTAssertEqual(owner.allWindows.map(\.windowID), hosts.map(\.windowID))
            XCTAssertTrue(owner.dormantHosts.isEmpty)
            XCTAssertEqual(coordinator.dormantCount, 0)
            for (index, host) in hosts.enumerated() {
                let entry = entries[index]
                guard let state = host.readyState else {
                    XCTFail("Missing live state for saved scene \(index) with \(visible) visible")
                    continue
                }
                XCTAssertTrue(owner.window(withID: host.windowID) === state)
                XCTAssertTrue(host.presented === state)
                XCTAssertTrue(state.nsWindow === windows[index])
                XCTAssertFalse(host.isAgentDetailDeferred, "Saved miniaturization alone is not a native sample")
                XCTAssertEqual(state.sceneID, entry.sceneID)
                let saved = state.sessionCaptureCandidate().entry
                XCTAssertEqual(saved?.workspaceID, entry.workspaceID)
                XCTAssertEqual(saved?.mcpToolsEnabled, false)

                guard entry.isMiniaturized == true else { continue }
                NotificationCenter.default.post(
                    name: NSWindow.didDeminiaturizeNotification, object: windows[index]
                )
                host.receiveScene(.constant(entry.sceneID), attached: true)
                XCTAssertTrue(host.readyState === state)
                XCTAssertEqual(host.materializationCount, 1)
            }
            XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), entries.map(\.sceneID))
            await fulfillment(of: [disabled], timeout: 5)
            observation?.cancel()
            for state in owner.allWindows {
                _ = await state.mcpServer.windowToolTransitionTail?.value
                XCTAssertFalse(state.mcpServer.windowToolsAreRequested)
                XCTAssertNil(owner.mcpEnabledWindow(withID: state.windowID))
            }
            await tearDown(owner, windows: windows)
        }
    }

    func testNativeRestoreOnlyConstructsVisibleWorkspaces() async {
        for visible in [5, 2, 6, 0, 54] {
            let owner = manager()
            let entries = rows(54, visible: visible)
            let windows = restore(entries, owner: owner)
            XCTAssertEqual(owner.sceneHosts.count, 54)
            XCTAssertEqual(owner.sceneHosts.compactMap(\.state).count, visible)
            XCTAssertEqual(owner.sceneHosts.compactMap(\.presented).count, visible)
            XCTAssertEqual(owner.allWindows.count, visible)
            XCTAssertEqual(owner.restoreCoordinator.dormantCount, 54 - visible)
            XCTAssertEqual(owner.restoreCoordinator.persistenceGate.pendingRestoreEntryCount, 0)
            XCTAssertEqual(owner.sceneHosts.map(\.sceneID), entries.compactMap(\.sceneID))
            for host in owner.sceneHosts.dropFirst(visible) {
                XCTAssertTrue(host.isDormant)
                XCTAssertNil(host.state)
                XCTAssertNil(host.presented)
                XCTAssertEqual(host.title, host.savedEntry?.workspaceName)
            }
            await tearDown(owner, windows: windows)
        }
    }

    func testRevokedWakeDiscardsCompositionButKeepsSavedSceneForReveal() async throws {
        let owner = manager()
        let entries = rows(1, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let result = await host.wake(reveal: false) { host.state == nil }
        XCTAssertNil(result)
        XCTAssertEqual(host.materializationCount, 1)
        XCTAssertNil(host.state)
        XCTAssertTrue(host.isDormant)
        XCTAssertEqual(owner.captureCurrentSessionForTesting().windows.map(\.sceneID), entries.map(\.sceneID))
        _ = await host.wake(reveal: true)
        XCTAssertEqual(host.materializationCount, 2)
        XCTAssertTrue(host.presented?.nsWindow === windows.first)
        await tearDown(owner, windows: windows)
    }

    func testDeniedWakeAndClosePreserveOtherShells() async throws {
        let owner = manager()
        let entries = rows(54, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let expired = await host.wake(reveal: false, timeout: .zero)
        XCTAssertNil(expired)
        XCTAssertNil(host.state)
        let denied = await host.wake(reveal: false, authorized: { false })
        XCTAssertNil(denied)
        XCTAssertNil(host.state)
        host.closeShell()
        XCTAssertEqual(owner.sceneHosts.count, 53)
        XCTAssertEqual(owner.restoreCoordinator.dormantCount, 53)
        XCTAssertEqual(owner.sceneHosts.compactMap(\.savedEntry).map(\.sceneID), entries.dropFirst().map(\.sceneID))
        await tearDown(owner, windows: windows)
    }

    func testDockRevealCoalescesWithBackgroundDemandAndKeepsNativeIdentity() async throws {
        let owner = manager()
        let entries = rows(2, visible: 0)
        let windows = restore(entries, owner: owner)
        let host = try XCTUnwrap(owner.sceneHosts.first)
        let background = Task { await host.wake(reveal: false, interactive: false) }
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: windows[0])
        background.cancel()
        let result = await background.value
        XCTAssertNil(result)
        _ = await host.wake(reveal: true)
        let state = try XCTUnwrap(host.state)
        XCTAssertTrue(state.nsWindow === windows[0])
        XCTAssertEqual(state.windowID, host.windowID)
        XCTAssertEqual(state.sceneID, entries[0].sceneID)
        XCTAssertTrue(host.presented === state)
        XCTAssertNil(owner.sceneHosts.last?.state)
        for event in [NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.post(name: event, object: windows[0])
            XCTAssertTrue(host.presented === state)
        }
        await tearDown(owner, windows: windows)
    }

    func testRoutingInventoryAndRevocationDoNotActivateSavedWindows() async {
        let owner = manager()
        var entries = rows(54, visible: 1)
        entries[17].mcpToolsEnabled = true
        let windows = restore(entries, owner: owner)
        XCTAssertEqual(owner.routingSceneCount, 54)
        XCTAssertTrue(owner.windowCountAndMode().isMultiWindowActive)
        XCTAssertEqual(owner.dormantHosts.count, 53)
        let disabled = owner.sceneHosts[1]
        let denied = await disabled.wakeForMCP(authorized: { true })
        XCTAssertNil(denied)
        let allowed = owner.sceneHosts[17]
        XCTAssertTrue(allowed.allowsMCPTools)
        let revoked = await allowed.wakeForMCP(authorized: { false })
        XCTAssertNil(revoked)
        XCTAssertNil(owner.mcpEnabledWindow(withID: allowed.windowID))
        XCTAssertEqual(owner.sceneHosts.compactMap(\.state).count, 1)
        XCTAssertEqual(owner.restoreCoordinator.dormantCount, 53)
        await tearDown(owner, windows: windows)
    }
}
