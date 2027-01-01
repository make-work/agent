import AppKit
import Combine
import Darwin
import Foundation
import ObjectiveC
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
@testable import RepoPromptApp
import RepoPromptCodexProvider
import RepoPromptDesignSystem
import RepoPromptDomainRuntime
@testable import RepoPromptSecureStorage
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptTestSandboxPreflight
import RepoPromptWorkspaceContext
import SwiftUI
import XCTest

/// Reports itself minimized without putting a test window in the Dock.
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
        in owner: WindowStatesManager,
        configure: (MainWindowSceneHost, AgentDetailTestWindow) -> Void = { _, _ in }
    ) throws -> (host: MainWindowSceneHost, state: WindowState, window: AgentDetailTestWindow) {
        _ = NSApplication.shared
        let key = UUID()
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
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
        return try (host, XCTUnwrap(host.readyState), window)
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

    func testEveryWindowUsesTheSameKeyManager() throws {
        let owner = manager()
        let first = try agentDetailScene(in: owner).state
        let second = try agentDetailScene(in: owner).state

        XCTAssertFalse(first === second)
        XCTAssertTrue(first.keyManager === second.keyManager)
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
        let opener = AppWindowOpener(currentTime: { .now })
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
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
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
        let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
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

    func testOnlyAWindowThatStartsHiddenWaitsForItsFirstShow() throws {
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let owner = manager()
        let scene = try agentDetailScene(in: owner)
        XCTAssertTrue(scene.host.awaitsFirstShow)
        XCTAssertNil(scene.host.presented)
        XCTAssertTrue(scene.host.readyState === scene.state && scene.host.state === scene.state)
        XCTAssertTrue(owner.window(withID: scene.host.windowID) === scene.state)
        XCTAssertEqual(log.events("present").last?["deferred"], 1)
        func startupLines() -> [[String: Int]] {
            log.events("deferred", phase: "windowPresentation").filter { $0["window"] == scene.host.windowID }
        }
        XCTAssertEqual(startupLines().map { $0["mini"] }, [1], "Says what AppKit reported when the window attached")
        scene.window.deminiaturize(nil)
        XCTAssertTrue(scene.host.presented === scene.state)
        XCTAssertEqual(startupLines().map { $0["deferred"] }, [1, 0])

        let direct = MainWindowSceneHost(state: scene.state)
        XCTAssertTrue(direct.presented === scene.state)
        direct.terminate()
        let late = try agentDetailScene(in: owner) { _, window in window.mini = false }
        late.window.mini = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: late.window)
        XCTAssertTrue(late.host.presented === late.state)
        let drawnAtOnce: [(MainWindowSceneHost, AgentDetailTestWindow) -> Void] = [
            { _, window in window.key = true },
            { _, window in window.shown = true },
            { host, _ in host.pendingRestorePlacement = .init(isMiniaturized: true) },
            { host, _ in host.sceneInteracted = true }
        ]
        for configure in drawnAtOnce {
            let scene = try agentDetailScene(in: owner, configure: configure)
            XCTAssertTrue(scene.host.presented === scene.state)
        }
    }

    func testOnlyPositiveTargetDemandEndsDeferralEvenWithoutPresentationSampling() throws {
        let owner = manager()
        let scene = try agentDetailScene(in: owner)
        let other = try agentDetailScene(in: owner)
        scene.state.removePresentationVisibilityObservers()
        scene.state.pendingPresentationVisibilityTask?.cancel()
        let center = NotificationCenter.default
        center.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        center.post(name: NSWindow.didChangeOcclusionStateNotification, object: scene.window)
        let proxy = try XCTUnwrap(scene.window.delegate as? InterceptingWindowDelegateProxy)
        proxy.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: other.window))
        XCTAssertTrue(scene.host.awaitsFirstShow)
        scene.window.setVisibleForTesting(true)
        XCTAssertFalse(scene.host.awaitsFirstShow)
        XCTAssertTrue(other.host.awaitsFirstShow)
        center.post(name: NSWindow.didBecomeMainNotification, object: other.window)
        XCTAssertFalse(other.host.awaitsFirstShow)
        let key = try agentDetailScene(in: owner)
        XCTAssertTrue(key.host.awaitsFirstShow)
        key.window.makeKeyAndOrderFront(nil)
        XCTAssertFalse(key.host.awaitsFirstShow)
        let replaced = try agentDetailScene(in: owner)
        XCTAssertTrue(replaced.host.awaitsFirstShow)
        replaced.window.delegate = nil
        XCTAssertFalse(replaced.host.awaitsFirstShow)
    }

    func testMembershipAndReplacementRetireOnlyTheOldDecisionAndCloseNeverMounts() throws {
        let owner = manager()
        let existing = makeWindow()
        let grouped = try agentDetailScene(in: owner) { _, window in
            window.addTabbedWindow(existing, ordered: .above)
        }
        XCTAssertGreaterThan(grouped.window.tabGroup?.windows.count ?? 0, 1)
        XCTAssertFalse(grouped.host.awaitsFirstShow)
        grouped.window.tabGroup?.removeWindow(existing)
        let scene = try agentDetailScene(in: owner)
        let sibling = makeWindow()
        XCTAssertTrue(scene.host.awaitsFirstShow)
        scene.window.addTabbedWindow(sibling, ordered: .above)
        XCTAssertFalse(scene.host.awaitsFirstShow)
        scene.window.tabGroup?.removeWindow(sibling)
        XCTAssertFalse(scene.host.awaitsFirstShow)

        for detach in [true, false] {
            let prior = try agentDetailScene(in: owner)
            let proxy = try XCTUnwrap(prior.window.delegate as? InterceptingWindowDelegateProxy)
            let replacement = makeWindow()
            XCTAssertTrue(prior.host.awaitsFirstShow)
            if detach { prior.host.attachWindow(nil) }
            prior.host.attachWindow(replacement)
            XCTAssertFalse(prior.host.awaitsFirstShow)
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
        XCTAssertNil(closing.host.presented)
        let interrupted = try agentDetailScene(in: owner)
        owner.setTerminatingForTesting(true)
        interrupted.host.requestContent()
        XCTAssertTrue(interrupted.host.awaitsFirstShow)
        owner.setTerminatingForTesting(false)
        interrupted.window.deminiaturize(nil)
        XCTAssertFalse(interrupted.host.awaitsFirstShow)
        let quitting = try agentDetailScene(in: owner)
        owner.setTerminatingForTesting(true)
        quitting.host.terminate()
        quitting.window.makeKeyAndOrderFront(nil)
        quitting.window.deminiaturize(nil)
        quitting.host.attachWindow(nil)
        XCTAssertNil(quitting.host.presented)
    }

    private struct HostedAgent: View {
        @ObservedObject var host: MainWindowSceneHost

        var body: some View {
            if let state = host.presented {
                AgentModeView(windowState: state, agentModeVM: state.agentModeViewModel, promptManager: state.promptManager)
                    .environmentObject(state)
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

    func testChatLinkRaisesItsWindowWhileTheProjectIsStillSettingUp() async throws {
        let tab = ComposeTabState(name: "Linked")
        let model = WorkspaceModel(name: "Linked", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            let (_, state, window) = try agentDetailScene(in: manager())
            let vm = state.agentModeViewModel
            let projects = state.workspaceManager
            let (held, setup) = AsyncStream<Void>.makeStream()
            vm.test_beforeWorkspaceSwitchAdoption = { _ in
                for await _ in held {}
            }
            defer {
                setup.finish()
                vm.test_beforeWorkspaceSwitchAdoption = nil
            }
            await projects.awaitInitialized()
            try await AsyncTestWait.waitUntil("Workspace projected") { projects.workspace(withID: workspace.id) != nil }
            let switched = await projects.requestWorkspaceSwitch(to: workspace, silent: true)
            XCTAssertTrue(switched.didSwitch)
            let active = try XCTUnwrap(projects.activeWorkspace)
            let adoption = try XCTUnwrap(vm.workspaceAdoption)
            XCTAssertNil(adoption.result)
            let fronts = window.fronts
            let link = Task {
                await AgentSharedSessionRouter.route(
                    window: state, route: .init(workspaceID: active.id, tabID: tab.id),
                    validatedWorkspace: active, canReadRunningTranscript: false
                )
            }
            try await AsyncTestWait.waitUntil("the link raises its window") { window.fronts > fronts }
            XCTAssertNil(adoption.result, "The window comes forward before the project is ready")
            setup.finish()
            _ = await link.value
        }
    }

    private func saveChat(
        _ sessionID: UUID, in tab: ComposeTabState, of workspace: WorkspaceModel, wakesPeriodically: Bool = false
    ) async throws {
        _ = try await AgentSessionDataService.shared.saveAgentSession(
            .init(
                id: sessionID, workspaceID: workspace.id, composeTabID: tab.id, name: tab.name,
                items: [AgentChatItemPersist(from: .user("Saved", sequenceIndex: 0))],
                agentKind: AgentProviderKind.claudeCode.rawValue,
                periodicIdleWakeEnabled: wakesPeriodically, periodicIdleWakeAllowsStandalone: wakesPeriodically
            ), for: workspace
        )
    }

    /// Chats of this window wait before they load, until the returned stream is finished.
    private func holdLoading(in vm: AgentModeViewModel) -> AsyncStream<Void>.Continuation {
        let (held, release) = AsyncStream<Void>.makeStream()
        let released = Task { for await _ in held {} }
        vm.test_beforePersistedHydrationExecution = { await released.value }
        return release
    }

    private func unsentTextFile(of workspace: WorkspaceModel) throws -> URL {
        try CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
            .deletingLastPathComponent().appendingPathComponent(AgentUnsentTextStore.filename)
    }

    private func releaseWriters(of hosts: [AgentSessionRuntimeHost]) async {
        await { @AgentSessionActor in
            for host in hosts where !host.scope.hasReleasedWriterClaims {
                _ = await AgentSessionHostDrainRuntime.shutdown([host.beginFinalShutdown()])
            }
        }()
    }

    func testAWindowThatStartsMinimizedDrawsOnceWhenFirstShownWithItsUnsentText() async throws {
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Current", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await saveChat(sessionID, in: tab, of: workspace)
            try await verifyFirstShow(of: workspace, tab: tab)
        }
    }

    private func verifyFirstShow(of model: WorkspaceModel, tab: ComposeTabState) async throws {
        let unsent = "Never sent 🪴"
        let file = try unsentTextFile(of: model)
        // As the previous run left it.
        try JSONEncoder().encode([tab.id.uuidString: [AgentQueuedDraft(text: unsent, tags: [], workflow: nil)]]).write(to: file)
        func savedTexts(_ tabID: UUID) throws -> [String]? {
            try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: file))[tabID.uuidString]?.map(\.text)
        }

        let owner = manager()
        let log = StartupPhaseLogTests.Recorder(ticks: [1])
        log.installLifecycleTrace()
        defer { log.resetLifecycleTrace() }
        let (host, state, window) = try agentDetailScene(in: owner)
        let vm = state.agentModeViewModel
        let view = NSHostingView(rootView: Optional(HostedAgent(host: host)))
        window.contentView = view
        defer { window.contentView = nil }
        func assertNothingDrawn(_ moment: String) {
            view.layoutSubtreeIfNeeded()
            XCTAssertNil(host.presented, moment)
            XCTAssertFalse(vm.isAgentModeActive, moment)
            XCTAssertTrue(log.events("created").isEmpty, moment)
            XCTAssertFalse(descendants(view).contains { $0 is NSSplitView || $0 is NSTextView }, moment)
        }
        let loading = holdLoading(in: vm)
        defer { loading.finish() }
        try await open(model, tabID: tab.id, in: state)
        assertNothingDrawn("After the project opened")
        let initiallyLoaded = await AgentSessionActor.run { vm.test_session(for: tab.id)?.hasLoadedPersistedState }
        XCTAssertNotEqual(initiallyLoaded, true)

        // Another chat's text rewrites the whole file; quitting then writes it once more.
        let otherTab = UUID()
        await AgentSessionActor.run {
            AgentUnsentTextStore.shared.record(
                .init(text: "Elsewhere", tags: [], workflow: nil), for: otherTab, in: model.id, by: vm.test_drafts
            )
        }
        await AgentUnsentTextStore.shared.flushAll()
        XCTAssertEqual(try savedTexts(tab.id), [unsent], "A chat that isn't loaded keeps its text")
        XCTAssertEqual(try savedTexts(otherTab), ["Elsewhere"])

        loading.finish()
        let session = await vm.ensureSessionReady(tabID: tab.id, expectedWorkspaceID: model.id)
        let restoredDraft = await AgentSessionActor.run { vm.test_drafts.text(for: tab.id) }
        XCTAssertEqual(restoredDraft, unsent)
        await AgentUnsentTextStore.shared.flushAll()
        XCTAssertEqual(try savedTexts(tab.id), [unsent])
        let questionID = UUID()
        await AgentSessionActor.run {
            session.pendingAskUser = AgentAskUserPendingState(interaction: AgentAskUserInteraction(
                id: questionID, questions: [AgentAskUserQuestion(id: "q", question: "Proceed?", options: [], allowsCustom: true)]
            ))
        }
        vm.notificationAttention.revealRequests.send(tab.id)
        state.promptManager.requestUserComposerActivation(tabID: UUID())
        assertNothingDrawn("After a tool loaded the chat")

        var focus: [UUID] = []
        let token = vm.ui.runInteraction.$pendingCardFocusRequest.compactMap { $0?.tabID }.sink { focus.append($0) }
        defer { token.cancel() }
        state.promptManager.requestUserComposerActivation(tabID: tab.id)
        XCTAssertTrue(host.presented === state)
        func draftEditor() -> NSTextView? {
            descendants(view).compactMap { $0 as? NSTextView }.first { $0.string == unsent }
        }
        try await AsyncTestWait.waitUntil("The composer shows the unsent text and the question has focus") {
            view.layoutSubtreeIfNeeded()
            return draftEditor() != nil && !focus.isEmpty
        }
        let editor = try XCTUnwrap(draftEditor())
        XCTAssertEqual(Set(focus), [tab.id])
        XCTAssertEqual(vm.ui.runInteraction.snapshot.pendingAskUser?.interaction.id, questionID)
        let isSameSession = await AgentSessionActor.run { vm.test_session(for: tab.id) === session }
        XCTAssertTrue(isSameSession)

        window.deminiaturize(nil)
        window.mini = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        host.attachWindow(window)
        host.requestContent()
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(vm.isAgentModeActive && host.presented === state && draftEditor() === editor)
        XCTAssertEqual(host.materializationCount, 1)
        XCTAssertEqual(log.events("contentRequested").count, 1)
        let created = log.events("created")
        XCTAssertEqual(
            created.compactMap { $0["branch"] }.sorted(),
            [AgentColumnWitness.Branch.sidebar.rawValue, AgentColumnWitness.Branch.detail.rawValue].sorted()
        )
        XCTAssertTrue(log.events("dismantled").isEmpty)
        view.rootView = nil
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(log.events("dismantled").compactMap { $0["mount"] }.sorted(), created.compactMap { $0["mount"] }.sorted())
        await AgentSessionActor.run { session.pendingAskUser = nil }
        let runtime = vm.runtimeHost
        await tearDown(owner, windows: [window])
        await releaseWriters(of: [runtime])
    }

    func testTextTypedBeforeTheChatOfANewlyShownWindowLoadsJoinsItsSavedText() async throws {
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Current", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await saveChat(sessionID, in: tab, of: workspace)
            let file = try unsentTextFile(of: workspace)
            try JSONEncoder().encode([tab.id.uuidString: [AgentQueuedDraft(text: "Saved text", tags: [], workflow: nil)]])
                .write(to: file)
            func savedTexts() throws -> [String]? {
                try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: file))[tab.id.uuidString]?.map(\.text)
            }
            let owner = manager()
            let (host, state, window) = try agentDetailScene(in: owner)
            let vm = state.agentModeViewModel
            let view = NSHostingView(rootView: HostedAgent(host: host))
            window.contentView = view
            defer { window.contentView = nil }
            let loading = holdLoading(in: vm)
            defer { loading.finish() }
            try await open(workspace, tabID: tab.id, in: state)

            window.deminiaturize(nil)
            @MainActor func composer() -> AttachmentAwareTextView? {
                // This window is never on a display. This stands in for one display refresh.
                vm.ui.screenUpdates.setVisible(true)
                view.layoutSubtreeIfNeeded()
                return descendants(view).lazy.compactMap { $0 as? AttachmentAwareTextView }.first
            }
            try await AsyncTestWait.waitUntil("The composer is drawn") { vm.isAgentModeActive && composer() != nil }
            for text in ["Typed", " text"] {
                let editor = try XCTUnwrap(composer())
                editor.insertText(text, replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
            }
            try await AsyncTestWait.waitUntil("The typed text is kept") {
                await AgentSessionActor.run { vm.test_drafts.text(for: tab.id) == "Typed text" }
            }
            let loadedWhileHeld = await AgentSessionActor.run { vm.test_session(for: tab.id)?.hasLoadedPersistedState }
            XCTAssertNotEqual(loadedWhileHeld, true)
            await AgentUnsentTextStore.shared.flushAll()
            XCTAssertEqual(try savedTexts(), ["Saved text", "Typed text"], "A quit now loses neither")

            loading.finish()
            _ = await vm.ensureSessionReady(tabID: tab.id, expectedWorkspaceID: workspace.id)
            let both = "Saved text\nTyped text"
            let mergedDraft = await AgentSessionActor.run { vm.test_drafts.text(for: tab.id) }
            XCTAssertEqual(mergedDraft, both)
            try await AsyncTestWait.waitUntil("The composer shows both texts") { composer()?.string == both }
            await AgentUnsentTextStore.shared.flushAll()
            XCTAssertEqual(try savedTexts(), [both])

            window.contentView = nil
            let runtime = vm.runtimeHost
            await tearDown(owner, windows: [window])
            await releaseWriters(of: [runtime])
        }
    }

    func testQuittingKeepsAnEditThatWasStillWaitingWhenQuitBegan() async throws {
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Current", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await saveChat(sessionID, in: tab, of: workspace)
            let file = try unsentTextFile(of: workspace)
            func savedTexts() throws -> [String: [String]] {
                try JSONDecoder().decode([String: [AgentQueuedDraft]].self, from: Data(contentsOf: file)).mapValues { $0.map(\.text) }
            }
            let owner = manager()
            let (_, state, window) = try agentDetailScene(in: owner)
            let vm = state.agentModeViewModel
            try await open(workspace, tabID: tab.id, in: state)
            _ = await vm.ensureSessionReady(tabID: tab.id, expectedWorkspaceID: workspace.id)
            try await AsyncTestWait.waitUntil("The saved text is read") { AgentUnsentTextStore.shared.isRead(workspace.id) }
            vm.storeDraftText(for: tab.id, "First")
            await vm.w25_drainPendingDraftWrites()
            let oracleInvocations = await OracleBackgroundInvocationRegistry()

            // Reserve the drain, as if the session actor were busy when the user typed and quit.
            vm.runtimeHost.w25SnapshotCache.withLock { $0.isDraftDrainScheduled = true }
            vm.storeDraftText(for: tab.id, "First and last")
            owner.signalTermination(oracleInvocations: oracleInvocations)
            await AgentUnsentTextStore.shared.flushAll()
            XCTAssertEqual(try savedTexts(), [tab.id.uuidString: ["First"]], "The first write does not wait for the edit")

            await owner.shutdownAllAgentSessions(oracleInvocations: oracleInvocations)
            XCTAssertEqual(try savedTexts(), [tab.id.uuidString: ["First and last"]])

            let runtime = vm.runtimeHost
            await tearDown(owner, windows: [window])
            await releaseWriters(of: [runtime])
        }
    }

    func testToolCallLinkedMessageQueuedMessageAndWakeReachAChatWhoseWindowWasNeverDrawn() async throws {
        let settings = GlobalSettingsStore.shared
        let paused = settings.scalarPreferences.agentMode?.automaticWakesPaused
        settings.setAutomaticWakesPaused(false, commit: false)
        defer { settings.updateAgentModeScalar(commit: false) { $0.automaticWakesPaused = paused } }
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Hidden", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Hidden", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        @MainActor final class Progress {
            var steps: [String] = []
        }
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await saveChat(sessionID, in: tab, of: workspace, wakesPeriodically: true)
            let claude = MonitorFakeNativeController()
            let progress = Progress()
            await claude.installOwnedRouteConnector { receipt in
                progress.steps.append("route requested")
                do {
                    _ = try await MonitorFakeNativeController.installFixtureRoute(receipt, tabID: tab.id)
                    progress.steps.append("route installed")
                } catch {
                    progress.steps.append("route failed: \(error)")
                    throw error
                }
            }
            let owner = manager()
            let (host, state, window) = try agentDetailScene(in: owner) { host, _ in
                host.claudeControllerFactoryForTesting = { _, _, _, _ in
                    Task { @MainActor in progress.steps.append("Claude created") }
                    return claude
                }
            }
            let transport = state.mcpServer.service
            let result: Result<Void, Error>
            do {
                try await exercise(workspace, host, state, window, claude, progress)
                result = .success(())
            } catch {
                result = .failure(error)
            }

            window.contentView = nil
            let runtime = state.agentModeViewModel.runtimeHost
            await tearDown(owner, windows: [window])
            await releaseWriters(of: [runtime])
            // The scope requires a stopped listener on entry. Join the provider's
            // transport before the fixture restores the previous runtime.
            if await ServerNetworkManager.shared.isRunning() { await transport.fullShutdown() }
            try result.get()
        }

        @MainActor func exercise(
            _ workspace: WorkspaceModel, _ host: MainWindowSceneHost, _ state: WindowState,
            _ window: AgentDetailTestWindow, _ claude: MonitorFakeNativeController, _ progress: Progress
        ) async throws {
            let view = NSHostingView(rootView: HostedAgent(host: host))
            window.contentView = view
            let vm = state.agentModeViewModel
            let loading = holdLoading(in: vm)
            defer { loading.finish() }
            try await open(workspace, tabID: tab.id, in: state)
            // This test's windows are not the ones the shared oversight service looks in.
            vm.agentSessionLinkPeriodicObserverIsLive = { _ in true }
            // No run starts for a provider that isn't connected, and tests have no saved connection.
            state.apiSettingsViewModel.isClaudeCodeConnected = true
            loading.finish()
            /// Where the message got to, for a wait that runs out.
            @MainActor func chatState() async -> String {
                let (runState, runID, loaded, pendingCount, hasClaude, rows): (String, String, Bool, Int, Bool, [String]) = await AgentSessionActor.run {
                    let session = vm.test_session(for: tab.id)
                    let rows = session?.items.suffix(4).map { "\($0.kind): \($0.text.prefix(200))" } ?? []
                    return (
                        String(describing: session?.runState),
                        String(describing: session?.runID),
                        session?.hasLoadedPersistedState == true,
                        session?.pendingInstructions.count ?? -1,
                        session?.claudeController != nil,
                        rows
                    )
                }
                return await """
                runState=\(runState) runID=\(runID) \
                loaded=\(loaded) pendingInstructions=\(pendingCount) \
                hasClaude=\(hasClaude) steps=\(progress.steps) \
                starts=\(claude.startOrResumeExistingSessionIDs.count) sent=\(claude.sentCount) shutdowns=\(claude.shutdownCount) \
                rows=\(rows)
                """
            }
            @MainActor func wait(for what: String, until isDone: @escaping @MainActor () async -> Bool) async throws {
                do {
                    try await AsyncTestWait.waitUntil(what, timeout: 60, condition: isDone)
                } catch {
                    await XCTFail("\(what): \(chatState())")
                    throw error
                }
            }
            @MainActor func waitUntilClaudeReceives(_ text: String) async throws {
                try await wait(for: "Claude receives: \(text)") {
                    await claude.sentMessages.contains { $0.contains(text) }
                }
                view.layoutSubtreeIfNeeded()
                XCTAssertNil(host.presented, text)
                XCTAssertTrue(host.awaitsFirstShow, text)
                XCTAssertFalse(vm.isAgentModeActive, text)
                XCTAssertEqual(window.fronts + window.restores, 0, text)
            }

            // Nothing asks for this chat, but its saved wake only counts down once it is loaded.
            try await wait(for: "The chat loads by itself and its wake counts down") {
                await AgentSessionActor.run { vm.test_session(for: tab.id)?.oversight.periodicDeadline != nil }
            }
            XCTAssertNil(host.presented)
            XCTAssertNil(vm.pendingTabIDForLoad, "The first show opens the tab chosen by then, not this one")

            // Every chat tool starts here.
            let session = await vm.ensureSessionReady(tabID: tab.id, expectedWorkspaceID: workspace.id)
            await vm.test_ensureRuntimeBootstrapped()
            let (boundSessionID, isLoaded) = await AgentSessionActor.run {
                (session.activeAgentSessionID, session.hasLoadedPersistedState)
            }
            XCTAssertEqual(boundSessionID, sessionID)
            XCTAssertTrue(isLoaded)

            let (endpoint, delivery) = try await { @AgentSessionActor () async throws -> (DomainAgentSessionLinkEndpointIdentity, AgentSessionLinkSendTransactionOutcome) in
                let links = vm.test_linkExecution
                let endpoint = try XCTUnwrap(links.agentSessionLinkObserverEndpoint(tabID: tab.id))
                let candidate = try XCTUnwrap(links.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: false))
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
                    liveness: { .init(observerEndpointIsLive: true, targetEndpointIsLive: true, targetWindowIsClosing: false) },
                    commitAuthorization: { .committed }
                )
                return (endpoint, delivery)
            }()
            // A delivered message may also be only saved, or saved with a run that failed to start.
            guard case let .delivered(sent) = delivery, sent.deliveryState == .runStarted else {
                return await XCTFail("No run started: \(delivery) \(chatState())")
            }
            try await waitUntilClaudeReceives("Run the tests")

            let enqueueOutcome = await vm.enqueueComposerMessage(tabID: tab.id, rawDraftSnapshot: "Then the docs")
            XCTAssertEqual(enqueueOutcome, .queued)
            await claude.completeLastTurn(text: "Done")
            try await waitUntilClaudeReceives("Then the docs")
            await claude.completeLastTurn(text: "Done")
            try await wait(for: "The chat is idle") {
                await AgentSessionActor.run {
                    AgentSessionLinkExecutionRuntime.agentSessionLinkPeriodicWakeSessionIsIdle(session)
                }
            }

            await { @AgentSessionActor in
                let wake = AgentSessionLinkAutoWakeAttempt(
                    wakeID: UUID(), observerEndpoint: endpoint, queueEpoch: nil, queueRevision: 0,
                    wakeFingerprint: nil, admissionBasis: .periodic, attemptedFingerprint: nil,
                    physicalOutcome: .notAttempted, phase: .scheduled, task: nil,
                    stopFence: AgentRunStartStopFence(session: session)
                )
                session.oversight.pendingAutoWake = wake
                await vm.test_linkExecution.agentSessionLinkRunPeriodicAttempt(wake, session: session)
            }()
            try await waitUntilClaudeReceives("[Periodic wake-up.")
            await AgentSessionActor.run {
                session.oversight.periodicIdleWakeEnabled = false
            }
            await claude.completeLastTurn(text: "Nothing due")
            try await wait(for: "The wake finished") {
                await AgentSessionActor.run { !session.runState.isActive }
            }
        }
    }

    /// Settings can belong to a window that has no contents yet, so its pages must not depend on them.
    func testSettingsPagesAndTheConnectionsSheetNeedNoDrawnWindow() throws {
        let owner = manager()
        let scene = try agentDetailScene(in: owner)
        let other = try agentDetailScene(in: owner)
        func request(_ name: Notification.Name, _ userInfo: [AnyHashable: Any]? = nil) -> (windowState: WindowState, page: SettingsTab)? {
            SettingsWindowCoordinator.pageRequest(from: Notification(name: name, userInfo: userInfo), windows: owner)
        }
        let named = try XCTUnwrap(request(.showCLIProvidersTab, ["windowID": scene.host.windowID]))
        XCTAssertTrue(named.windowState === scene.state)
        XCTAssertEqual(named.page, .cliProviders)
        let unnamed = try XCTUnwrap(request(.showMCPSettingsTab))
        XCTAssertTrue(unnamed.windowState === other.state)
        XCTAssertEqual(unnamed.page, .mcp)
        XCTAssertNil(request(.showCLIProvidersTab, ["windowID": -1]), "A closed window's request opens nothing")
        XCTAssertNil(scene.host.presented)
        XCTAssertNil(other.host.presented)

        let target = try agentDetailScene(in: .shared)
        MCPBackgroundModeCoordinator.shared.showConnectionsDashboard(windowID: target.host.windowID)
        XCTAssertTrue(target.host.presented === target.state)
        XCTAssertTrue(target.state.wantsMCPStatusSheet, "Kept for the contents, which are only now being drawn")
    }

    /// The calling tool waits for this answer, and only the window's contents can ask for it.
    func testAWorkspaceSwitchThatNeedsAnAnswerShowsItsUndrawnWindow() async throws {
        let owner = manager()
        let scene = try agentDetailScene(in: owner)
        let sibling = try agentDetailScene(in: owner)
        let tab = ComposeTabState(name: "Current")
        let current = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        let next = WorkspaceModel(name: "Next", repoPaths: [])
        await seedAgentDetailWorkspace(current, in: scene.state)
        let workspaces = scene.state.workspaceManager
        workspaces.workspaces = [current, next]
        workspaces.acceptedCatalogMembership = ([current.id, next.id], [])
        workspaces.registerSwitchSessionProvider(StaticWorkspaceSwitchSessionProvider(id: "busy"))
        XCTAssertNil(scene.host.presented)

        let request = Task { await workspaces.requestWorkspaceSwitch(to: next) }
        try await AsyncTestWait.waitUntil("The window comes up with its question") { scene.host.presented === scene.state }
        XCTAssertEqual(scene.window.restores, 1)
        XCTAssertEqual(scene.window.fronts, 0, "Shown without taking the keyboard")
        let question = try XCTUnwrap(workspaces.pendingSwitchConfirmation, "Showing it answers nothing")
        XCTAssertNil(sibling.host.presented)
        XCTAssertEqual(sibling.window.restores, 0)

        workspaces.resolveSwitchConfirmation(id: question.id, allow: false)
        let result = await request.value
        XCTAssertFalse(result.didSwitch)
        XCTAssertEqual(workspaces.activeWorkspaceID, current.id)
    }

    #if DEBUG
        func testNormalSettingsReopensWizardWithoutClaimingOrRedirectingWorkspace() async throws {
            let windows = manager()
            let target = try agentDetailScene(in: windows) { host, _ in host.automaticProviderModelDiscoveryEnabledForTesting = false }
            let other = try agentDetailScene(in: windows) { host, _ in host.automaticProviderModelDiscoveryEnabledForTesting = false }
            let tab = ComposeTabState(name: "Current")
            let workspace = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
            await seedAgentDetailWorkspace(workspace, in: target.state)
            let presentation = AgentOnboardingPresentationCoordinator()
            presentation.updateProgress(provider: false, project: false)
            let settings = SettingsWindowCoordinator(presentation: presentation)
            let pending = MinibrainProfileBootstrap.pendingSetupTransaction
            let first = try XCTUnwrap(settings.route(windowState: other.state, selectedTab: .agentModels))
            let wizard = try XCTUnwrap(settings.route(windowState: target.state, selectedTab: .setupWizard))
            XCTAssertTrue(first.model === wizard.model)
            XCTAssertTrue(wizard.windowState === target.state)
            XCTAssertNil(wizard.firstLaunch)
            XCTAssertEqual(wizard.model.selectedTab, .setupWizard)
            XCTAssertNil(presentation.setupWindowID)
            XCTAssertEqual(target.state.workspaceManager.activeWorkspaceID, workspace.id)
            XCTAssertEqual(target.state.promptManager.activeComposeTabID, tab.id)
            XCTAssertEqual(MinibrainProfileBootstrap.pendingSetupTransaction, pending)
        }

        func testClaimedWizardKeepsNamedSettingsTargetsAcross35Windows() async throws {
            let windows = manager()
            let states = try (0 ..< 35).map { _ in
                try agentDetailScene(in: windows) { host, _ in host.automaticProviderModelDiscoveryEnabledForTesting = false }.state
            }
            let presentation = AgentOnboardingPresentationCoordinator()
            presentation.updateProgress(provider: false, project: false)
            let settings = SettingsWindowCoordinator(presentation: presentation)
            let owner = states[17]
            let editor = try XCTUnwrap(settings.route(windowState: states[0], selectedTab: .agentPermissions))
            var focuses = 0
            XCTAssertTrue(presentation.claimSetup(
                windowID: owner.windowID, pending: true, visible: true, empty: true, intent: .empty,
                busy: false, chooserDue: false, focus: { focuses += 1 }
            ))
            settings.closeStandaloneWizard()
            let model = try XCTUnwrap(presentation.setup?.model)
            XCTAssertEqual(model.selectedTab, .setupWizard)
            let pages = SettingsView.sidebarSectionOrder.flatMap { SettingsView.tabs(in: $0) }
            XCTAssertEqual(pages.count, 19)
            for page in pages {
                XCTAssertNil(settings.route(windowState: owner, selectedTab: page))
                XCTAssertEqual(model.selectedTab, page)
            }
            editor.model.select(.setupWizard)
            XCTAssertEqual(editor.model.selectedTab, .agentPermissions)
            XCTAssertEqual(model.selectedTab, .setupWizard)
            XCTAssertEqual(focuses, pages.count + 1)
            XCTAssertNil(settings.route(windowState: states[1], selectedTab: .manageWorkspaces, hasAttachedSheet: true))
            XCTAssertEqual(editor.model.selectedTab, .agentPermissions, "Do not replace the editor under its sheet")
            let beforeRequests = focuses
            for state in states {
                let note = Notification(name: .showAgentPermissionsSettingsTab, userInfo: ["windowID": state.windowID])
                let request = try XCTUnwrap(SettingsWindowCoordinator.pageRequest(from: note, windows: windows))
                let root = settings.route(windowState: request.windowState, selectedTab: request.page)
                if state === owner {
                    XCTAssertNil(root)
                    XCTAssertEqual(model.selectedTab, .agentPermissions)
                } else {
                    XCTAssertTrue(root?.windowState === state)
                    XCTAssertTrue(root?.model === editor.model)
                    XCTAssertNil(root?.firstLaunch)
                    XCTAssertEqual(model.selectedTab, .setupWizard)
                }
                XCTAssertNil(settings.route(windowState: state, selectedTab: .setupWizard))
                XCTAssertEqual(presentation.setupWindowID, owner.windowID)
            }
            XCTAssertEqual(focuses - beforeRequests, states.count + 1, "Every wizard request and only the owner's permissions request")
            for name in [Notification.Name.showCLIProvidersTab, .showAPISettingsTab, .showAgentsMapSettingsTab, .showAgentModeSettingsTab] {
                let request = try XCTUnwrap(SettingsWindowCoordinator.pageRequest(from: Notification(name: name, object: owner), windows: windows))
                XCTAssertNil(settings.route(windowState: request.windowState, selectedTab: request.page))
                XCTAssertEqual(model.selectedTab, request.page)
            }
            XCTAssertEqual(model.selectedTab, .setupWizard)
            model.selectedTab = .agentPermissions
            XCTAssertNil(settings.route(windowState: states[1])) // Settings menu and shortcut
            XCTAssertEqual(model.selectedTab, .setupWizard)
            let before = focuses
            let finished = try await presentation.finish(windowID: owner.windowID) {
                XCTAssertNil(settings.route(windowState: owner, selectedTab: .cliProviders))
                XCTAssertEqual(model.selectedTab, .setupWizard)
                XCTAssertEqual(focuses, before)
                return false
            }
            XCTAssertFalse(finished)
            XCTAssertTrue(presentation.setup?.model === model)
            presentation.releaseSetup(windowID: owner.windowID)
            let normal = try XCTUnwrap(settings.route(windowState: states[3]))
            XCTAssertTrue(normal.windowState === states[3])
            XCTAssertFalse(normal.model === model)
            XCTAssertNil(normal.firstLaunch)
            normal.model.select(.setupWizard)
            XCTAssertEqual(normal.model.selectedTab, .setupWizard)
            XCTAssertTrue(presentation.claimSetup(windowID: owner.windowID, pending: true, visible: true, empty: true, intent: .empty, busy: false, chooserDue: false))
            settings.closeStandaloneWizard()
            XCTAssertNil(settings.route(windowState: states[3], selectedTab: .agentMode))
            presentation.releaseSetup(windowID: owner.windowID)
            let reopened = try XCTUnwrap(settings.route(windowState: owner))
            XCTAssertFalse(reopened.model === normal.model, "An existing standalone wizard must be retired at claim")
        }
    #endif

    func testSetupWizardIsOfferedOnlyBeforeAProviderOrAProject() async throws {
        let (state, presentation, suite) = try await setupWizardWindow()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (provider, project) in [(false, false), (true, false), (false, true), (true, true)] {
            setUp(state, provider: provider, project: project)
            let offered = !provider && !project
            let page = offered ? SettingsTab.setupWizard : .cliProviders
            for (requested, saved) in [(nil, nil), (nil, "setupWizard"), (.setupWizard, nil), (.agentMode, nil)] as [(SettingsTab?, String?)] {
                defaults.set(saved, forKey: "settings.lastPage")
                let settings = SettingsWindowCoordinator(presentation: presentation, preferences: defaults)
                let model = try XCTUnwrap(settings.route(windowState: state, selectedTab: requested)).model
                XCTAssertEqual(model.selectedTab.destination, page, "\(provider) \(project) \(String(describing: requested)) \(saved ?? "")")
                XCTAssertEqual(model.offersWizard, offered)
            }
            let editor = SettingsWindowCoordinator(presentation: presentation)
            let model = try XCTUnwrap(editor.route(windowState: state, selectedTab: .chats)).model
            XCTAssertEqual(SettingsView.listed(SettingsView.tabs(in: .setup), showsWizard: model.offersWizard).contains(.setupWizard), offered)
            XCTAssertEqual(SettingsView.listed(SettingsView.searchResults(for: "setup guide"), showsWizard: model.offersWizard), offered ? [.setupWizard] : [])
            XCTAssertEqual(try XCTUnwrap(editor.route(windowState: state, selectedTab: .setupWizard)).model.selectedTab, page, "An open window asked for the wizard")
        }
    }

    func testAnOpenSetupWizardStaysUntilSetupIsFinished() async throws {
        let (state, presentation, _) = try await setupWizardWindow()
        setUp(state, provider: false, project: false)
        let model = try XCTUnwrap(SettingsWindowCoordinator(presentation: presentation).route(windowState: state, selectedTab: .setupWizard)).model

        setUp(state, provider: true, project: false)
        model.select(.cliProviders)
        XCTAssertTrue(model.offersWizard, "Step two is still to do")
        model.select(.setupWizard)
        XCTAssertEqual(model.selectedTab, .setupWizard)
        let other = SettingsWindowModel(selectedTab: .chats, presentation: presentation)
        XCTAssertFalse(other.offersWizard, "A window that never opened it does not gain it")

        setUp(state, provider: true, project: true)
        XCTAssertEqual(model.selectedTab, .setupWizard, "Finishing does not replace the page on screen")
        model.select(.cliProviders)
        XCTAssertFalse(model.offersWizard)
        model.select(.setupWizard)
        XCTAssertEqual(model.selectedTab, .cliProviders)

        setUp(state, provider: false, project: true)
        XCTAssertFalse(model.offersWizard, "Disconnecting later does not bring it back")
    }

    #if DEBUG
        /// A link opened a project at first launch, so the wizard never came up by itself.
        func testAPendingFirstLaunchKeepsTheWizardUntilItIsFinished() async throws {
            let (state, _, _) = try await setupWizardWindow()
            let presentation = AgentOnboardingPresentationCoordinator()
            presentation.updateProgress(provider: false, project: true)
            let pending = OSAllocatedUnfairLock(initialState: true)
            let (finished, finish) = AsyncStream<Void>.makeStream()
            let waiting = expectation(description: "discovery waits for setup")
            try await AgentOnboardingGate.$testSetupPending.withValue({ pending.withLock { $0 } }) {
                try await AgentOnboardingGate.$testSetupWait.withValue({
                    waiting.fulfill()
                    for await _ in finished {}
                }) {
                    var discovered = false
                    let discovery = AgentOnboardingGate.discoveryTask { discovered = true }
                    @MainActor func claim(manual: Bool) -> Bool {
                        presentation.claimSetup(
                            windowID: 7, pending: true, visible: true, empty: true, intent: .empty, busy: false, chooserDue: false, manual: manual
                        )
                    }
                    presentation.noteExplicitDestination()
                    XCTAssertFalse(claim(manual: false))
                    XCTAssertTrue(presentation.offersWizard, "Help and the workspace chooser")
                    let settings = SettingsWindowCoordinator(presentation: presentation)
                    let model = try XCTUnwrap(settings.route(windowState: state, selectedTab: .chats)).model
                    XCTAssertTrue(model.offersWizard)
                    model.select(.setupWizard)
                    XCTAssertEqual(model.selectedTab, .setupWizard)
                    model.select(.chats)

                    XCTAssertTrue(claim(manual: true), "An empty window can finish it")
                    await fulfillment(of: [waiting], timeout: 5)
                    XCTAssertFalse(discovered)
                    let saved = try await presentation.finish(windowID: 7) {
                        pending.withLock { $0 = false }
                        finish.finish()
                        return true
                    }
                    XCTAssertTrue(saved)
                    presentation.releaseSetup(windowID: 7)
                    await discovery.value
                    XCTAssertTrue(discovered)
                    XCTAssertFalse(presentation.offersWizard)
                }
            }
        }
    #endif

    func testCheckingProvidersNeitherShowsNorHidesTheSetupWizard() async throws {
        let (state, presentation, _) = try await setupWizardWindow()
        for offered in [true, false] {
            setUp(state, provider: !offered, project: false)
            let before = presentation.progress
            state.apiSettingsViewModel.isCodexConnected = false
            state.apiSettingsViewModel.setIsContextBuilderProviderValidationComplete(false)
            state.apiSettingsViewModel.refreshDirectConnectedCLIProviders()
            XCTAssertNil(state.apiSettingsViewModel.hasConnectedProvider)
            XCTAssertEqual(presentation.progress, before)
            XCTAssertEqual(before == .notStarted, offered)
        }
    }

    /// A real window whose provider checks are stopped, so each test sets what they found.
    private func setupWizardWindow() async throws -> (WindowState, AgentOnboardingPresentationCoordinator, String) {
        let state = try agentDetailScene(in: manager()).state
        state.apiSettingsViewModel.prepareForWindowClose()
        await seedAgentDetailWorkspace(WorkspaceModel(name: "Current", repoPaths: []), in: state)
        let suite = "SetupWizard.\(UUID())"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return (state, .shared, suite)
    }

    private func setUp(_ state: WindowState, provider: Bool, project: Bool) {
        let settings = state.apiSettingsViewModel
        settings.isClaudeCodeConnected = false
        settings.isOpenCodeConnected = false
        settings.isCursorConnected = false
        settings.isGrokBuildConnected = false
        settings.isCodexConnected = provider
        settings.setIsContextBuilderProviderValidationComplete(true)
        settings.refreshDirectConnectedCLIProviders()
        state.workspaceManager.workspaces[0].repoPaths = project ? ["/Projects/app"] : []
    }

    func testEmbeddedSetupHasNoLaunchActionsAndProviderNavigationKeepsCurrentWorkspace() async throws {
        let windows = manager()
        let target = try agentDetailScene(in: windows)
        let tab = ComposeTabState(name: "Current")
        let workspace = WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        await seedAgentDetailWorkspace(workspace, in: target.state)
        let state = target.state
        let pending = MinibrainProfileBootstrap.pendingSetupTransaction
        let owner = AgentOnboardingPresentationCoordinator.shared.setupWindowID
        var visited: [SettingsTab] = []
        let page = AgentSetupView(apiSettingsVM: state.apiSettingsViewModel, openProject: { XCTFail("Unexpected picker") }) {
            visited.append($0)
        }
        XCTAssertNil(page.firstLaunch)
        page.onNavigate(.cliProviders)
        page.onNavigate(.agentsMap)
        XCTAssertEqual(visited, [.cliProviders, .agentsMap])
        XCTAssertEqual(state.workspaceManager.activeWorkspaceID, workspace.id)
        XCTAssertEqual(MinibrainProfileBootstrap.pendingSetupTransaction, pending)
        XCTAssertEqual(AgentOnboardingPresentationCoordinator.shared.setupWindowID, owner)
        XCTAssertFalse(state.wantsSetupGuide)
    }

    func testTheSetupGuideOpensInAWindowThatWasNeverDrawnAndStaysOpen() async throws {
        let target = try agentDetailScene(in: .shared)
        let tab = ComposeTabState(name: "Current")
        await seedAgentDetailWorkspace(
            WorkspaceModel(name: "Current", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id), in: target.state
        )
        var settings: [SettingsTab] = []
        MCPBackgroundModeCoordinator.shared.showSetupGuide { state, page in
            XCTAssertTrue(state === target.state)
            settings.append(page)
        }
        if MCPFilesystemIdentity.current.product == .minibrainAgent {
            XCTAssertEqual(settings, [.setupWizard])
            XCTAssertFalse(target.state.wantsSetupGuide)
            XCTAssertEqual(target.state.promptManager.activeComposeTabID, tab.id)
            return
        }
        XCTAssertTrue(settings.isEmpty)
        XCTAssertTrue(target.host.presented === target.state)
        XCTAssertTrue(target.state.wantsSetupGuide, "Kept for the contents, which are only now being drawn")

        // What the contents do when they first appear.
        let model = ContentViewModel(state: target.state)
        model.evaluateInitialRouteIfNeeded()
        XCTAssertEqual(model.rootRoute, .main)
        model.showSetupGuideIfWanted()
        try await AsyncTestWait.waitUntil("The guide opened") { !target.state.wantsSetupGuide }
        let settled = expectation(description: "Every route update queued before now has run")
        RunLoop.main.perform { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 5)
        XCTAssertEqual(model.rootRoute, .workspaceEntry)
        XCTAssertEqual(model.workspaceEntryTab, .setupGuide)
    }

    func testFirstShowOfAReaderBuildsItsProjectionWithoutAcquiringWriter() async throws {
        let sessionID = UUID()
        let tab = ComposeTabState(name: "Shared", activeAgentSessionID: sessionID)
        let model = WorkspaceModel(name: "Reader", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id)
        try await CanonicalSavedWorkspaceFixture.run(model) { workspace in
            try await saveChat(sessionID, in: tab, of: workspace)
            let owner = manager()
            // A project can have a writer before its first window opens. Hold that writer
            // through first show so an idle chat cannot hand off to the reader.
            let windows = WindowStatesManager.shared
            let links = windows.agentSessionLinksHost
            windows.beginPreparedOversightPreparation(sessionID)
            defer { windows.endPreparedOversightPreparation(sessionID) }
            let writer = try await links.prepareSavedOversightTarget(sessionID, isStillAuthorized: { true }).get()
            let writerHost = try await AgentSessionActor.run {
                XCTAssertEqual(writer.session.activeAgentSessionID, sessionID)
                return try XCTUnwrap(writer.scope.executableHost)
            }
            let reader = try agentDetailScene(in: owner)
            try await open(workspace, tabID: tab.id, in: reader.state)
            let vm = reader.state.agentModeViewModel
            let log = StartupPhaseLogTests.Recorder(ticks: [1])
            log.installLifecycleTrace()
            defer { log.resetLifecycleTrace() }
            let view = NSHostingView(rootView: HostedAgent(host: reader.host))
            reader.window.contentView = view
            let store = vm.ui.sharedSession
            func branches() -> [Int] {
                log.events("created").compactMap { $0["branch"] }
            }
            typealias Branch = AgentColumnWitness.Branch
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(reader.host.awaitsFirstShow && branches().isEmpty)
            reader.window.deminiaturize(nil)
            try await AsyncTestWait.waitUntil("Shared detail built") {
                view.layoutSubtreeIfNeeded()
                return store.current?.tabID == tab.id && branches().contains(Branch.sharedReader.rawValue)
            }
            let projection = try XCTUnwrap(store.current)
            XCTAssertTrue(projection.isCurrent())
            store.unavailableTabID = tab.id
            try await AsyncTestWait.waitUntil("Unavailable reader stays nonwritable") {
                view.layoutSubtreeIfNeeded()
                return branches().last == Branch.unavailable.rawValue
            }
            XCTAssertFalse(branches().contains(Branch.detail.rawValue))
            XCTAssertNil(vm.sessions[tab.id])
            await AgentSessionActor.run {
                XCTAssertTrue(writer.isCurrent)
                XCTAssertTrue(writerHost.scope.sessions[tab.id] === writer.session)
                XCTAssertFalse(writer.scope.presentation.hasPresenter(for: writer.session))
            }
            reader.window.contentView = nil
            let readerHost = vm.runtimeHost
            await tearDown(owner, windows: [reader.window])
            await releaseWriters(of: [readerHost])
            let drain = await links.startSavedHostRetirement(writerHost, sessionID: sessionID, destructive: false)
            let outcome = await drain.wait(until: .now.advanced(by: .seconds(5)))
            XCTAssertEqual(outcome, .released)
        }
    }

    #if DEBUG
        func testAFocusChangeRedrawsOnlyTheRunningTimer() {
            struct Row: View, Equatable {
                let onBody: () -> Void
                let onTimer: () -> Void

                nonisolated static func == (_: Row, _: Row) -> Bool {
                    true
                }

                var body: some View {
                    let _ = onBody()
                    AgentLiveSecondsView { date in
                        let _ = onTimer()
                        Text(verbatim: "\(date)")
                    }
                }
            }
            var rows = 0
            var timers = 0
            func root(_ focus: ControlActiveState) -> some View {
                Row(onBody: { rows += 1 }, onTimer: { timers += 1 })
                    .equatable()
                    .environment(\.controlActiveState, focus)
            }
            let view = NSHostingView(rootView: root(.inactive))
            view.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
            view.layoutSubtreeIfNeeded()
            let mounted = rows
            XCTAssertGreaterThan(mounted, 0)
            for focus in [ControlActiveState.key, .inactive] {
                let before = timers
                view.rootView = root(focus)
                view.layoutSubtreeIfNeeded()
                XCTAssertGreaterThan(timers, before, "The timer must follow the window's focus")
            }
            XCTAssertEqual(rows, mounted, "A focus change must not redraw the row around the timer")
        }

        func testUnrelatedPublishesLeaveSidebarAndChatAloneAndTheirOwnChangesReachThem() async throws {
            let previousOverride = AgentModePerfDiagnostics.debugProcessOverrideEnabled
            AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(true)
            defer { AgentModePerfDiagnostics.setDebugProcessOverrideEnabled(previousOverride) }
            let scene = try agentDetailScene(in: manager()) { _, window in window.mini = false }
            let state = scene.state
            let workspaces = state.workspaceManager
            let tab = ComposeTabState(name: "Chat")
            let otherTab = ComposeTabState(name: "Other chat")
            // Same label, so only the ID tells the two workspaces apart.
            let first = WorkspaceModel(name: "Same", repoPaths: [], composeTabs: [tab, otherTab], activeComposeTabID: tab.id)
            let second = WorkspaceModel(name: "Same", repoPaths: [], composeTabs: [tab, otherTab], activeComposeTabID: tab.id)
            await seedAgentDetailWorkspace(first, in: state)
            workspaces.workspaces.append(second)
            let view = NSHostingView(
                rootView: AgentModeView(
                    windowState: state, agentModeVM: state.agentModeViewModel, promptManager: state.promptManager
                )
                .environmentObject(state)
                .environment(\.agentModePerfRecorder, AppAgentModePerfRecorder())
            )
            scene.window.contentView = view
            defer { scene.window.contentView = nil }

            let sidebar = "agentSessionsSidebar"
            let chat = "agentChatDetail"
            let transcript = "agentTranscriptPane"
            func bodies(_ names: String...) -> Int {
                let counters = AgentModePerfDiagnostics.debugStateSnapshot(lineLimit: 1)["counters"] as? [String: Int]
                return names.reduce(0) { $0 + (counters?["ui.body.\($1)"] ?? 0) }
            }
            func layoutTree(_ root: NSView) {
                root.layoutSubtreeIfNeeded()
                for subview in root.subviews {
                    layoutTree(subview)
                }
            }
            // This window is never on a display, so its redraws would wait for ever. Count it as
            // visible, which also stands in for one display refresh.
            let screenUpdates = state.agentModeViewModel.ui.screenUpdates
            func settle() async {
                for _ in 0 ..< 5 {
                    let rendered = expectation(description: "Run loop turn rendered")
                    RunLoop.main.perform {
                        MainActor.assumeIsolated {
                            screenUpdates.setVisible(true)
                            layoutTree(view)
                            rendered.fulfill()
                        }
                    }
                    await fulfillment(of: [rendered], timeout: 2)
                }
            }
            func assertReachesSidebar(_ change: String, _ apply: () -> Void) async throws {
                await settle()
                let before = bodies(sidebar)
                apply()
                try await AsyncTestWait.waitUntil("\(change) reaches the sidebar") {
                    screenUpdates.setVisible(true)
                    layoutTree(view)
                    return bodies(sidebar) > before
                }
            }

            // Everything the view and its sidebar observe, except the two stores the view creates itself.
            var triggers: [String] = []
            var observations: Set<AnyCancellable> = []
            func watch(_ name: String, _ object: some ObservableObject) {
                object.objectWillChange.sink { _ in
                    let callers = Thread.callStackSymbols.filter { $0.contains("RepoPromptApp") }.prefix(6)
                    triggers.append(([name] + callers).joined(separator: "\n    "))
                }
                .store(in: &observations)
            }
            watch("WindowState", state)
            watch("PromptViewModel", state.promptManager)
            watch("AgentWindowSessionStore", state.agentModeViewModel.ui.sharedSession)
            watch("AgentSessionSidebarUIStore", state.agentModeViewModel.ui.sessionSidebar)
            watch("AgentTranscriptUIStore", state.agentModeViewModel.ui.transcript)
            watch("AgentRunInteractionUIStore", state.agentModeViewModel.ui.runInteraction)
            watch("MainWindowSceneHost", scene.host)
            watch("FontScaleManager", FontScaleManager.shared)
            watch("WorkspaceManagerViewModel", workspaces)

            /// Runs one period and returns its sidebar, chat, and transcript rebuilds, logging what was published before each.
            func rebuilds(_ period: String, _ update: () -> Void) async -> Int {
                let start = bodies(sidebar, chat, transcript)
                for round in 1 ... 10 {
                    let before = (bodies(sidebar), bodies(chat), bodies(transcript))
                    triggers = []
                    update()
                    await settle()
                    let count = (bodies(sidebar) - before.0, bodies(chat) - before.1, bodies(transcript) - before.2)
                    guard count != (0, 0, 0) else { continue }
                    let causes = triggers.isEmpty ? "nothing watched" : triggers.joined(separator: "\n  ")
                    print("[Rebuild] \(period), round \(round): sidebar \(count.0), chat \(count.1), transcript \(count.2) after\n  \(causes)")
                }
                return bodies(sidebar, chat, transcript) - start
            }

            try await AsyncTestWait.waitUntil("Sidebar and chat mounted") {
                layoutTree(view)
                return [sidebar, chat, transcript, "composer"].allSatisfy { bodies($0) > 0 } && state.agentModeViewModel.isAgentModeActive
            }

            // Work left over from opening the window also rebuilds them. Start only after a period
            // without updates has had no rebuild, so the same period with them must have none.
            var control = 0
            var quiet = false
            while !quiet, control < 20 {
                control += 1
                quiet = await rebuilds("control \(control)") {} == 0
            }
            XCTAssertTrue(quiet, "The sidebar or the chat keeps rebuilding without any update")

            var publishes = 0
            workspaces.objectWillChange.sink { publishes += 1 }.store(in: &observations)
            let caused = await rebuilds("updates") { workspaces.activePresetIsDirty.toggle() }
            // Background work may publish too. More of it only makes the next check stricter.
            XCTAssertGreaterThanOrEqual(publishes, 10)
            XCTAssertEqual(caused, 0, "An unrelated workspace publish must not rebuild the sidebar or the chat")

            let prompt = state.promptManager
            let promptCaused = await rebuilds("prompt updates") {
                prompt.promptText += "x"
                prompt.instructionsHeight += 1
            }
            XCTAssertEqual(promptCaused, 0, "A prompt value neither shows must not rebuild the sidebar or the chat")

            // The window's root view and its toolbar observe the window state.
            var windowPublishes = 0
            state.objectWillChange.sink { windowPublishes += 1 }.store(in: &observations)
            let focusCaused = await rebuilds("focus changes") {
                let before = windowPublishes
                state.isCurrentlyFocused.toggle()
                XCTAssertEqual(windowPublishes, before, "A focus change must not redraw the window")
            }
            XCTAssertEqual(focusCaused, 0, "A focus change must not rebuild the sidebar or the chat")

            let beforeChatRedraws = (chat: bodies(chat), transcript: bodies(transcript), composer: bodies("composer"))
            _ = await rebuilds("chat redraws") { state.agentModeViewModel.ui.transcript.objectWillChange.send() }
            XCTAssertGreaterThan(bodies(transcript), beforeChatRedraws.transcript)
            XCTAssertEqual(bodies(chat), beforeChatRedraws.chat, "A transcript redraw must stay inside the fixed-size host")
            XCTAssertEqual(bodies("composer"), beforeChatRedraws.composer, "A chat redraw must not rebuild the composer")

            await prompt.switchComposeTab(otherTab.id)
            try await AsyncTestWait.waitUntil("Switching chat reaches the sidebar and the chat") {
                screenUpdates.setVisible(true)
                layoutTree(view)
                return [sidebar, chat, transcript].allSatisfy { bodies("\($0).tab.\(otherTab.id.uuidString)") > 0 }
            }

            try await assertReachesSidebar("Switching workspace") { workspaces.setActiveWorkspaceID(second.id) }
            try await assertReachesSidebar("Closing the workspace") { workspaces.setActiveWorkspaceID(nil) }
            try await assertReachesSidebar("Opening a workspace") { workspaces.setActiveWorkspaceID(first.id) }
        }
    #endif

    func testWindowContentViewEagerlyRestoresMinimizedScenesWithMCPDisabled() async {
        // Exercise both an entirely minimized launch and a minimized sibling of a visible window.
        for visible in [0, 1] {
            let owner = manager()
            let entries = rows(2, visible: visible)
            let coordinator = owner.restoreCoordinator
            coordinator.beginLoading(awaitNativeRestoration: true)
            let hosts = entries.map { entry in
                MainWindowSceneHost(sceneSample: .init(initial: entry.sceneID, stateInitial: entry.sceneID), windowStatesManager: owner)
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
            for (index, host) in hosts.enumerated() {
                let entry = entries[index]
                guard let state = host.readyState else {
                    XCTFail("Missing live state for saved scene \(index) with \(visible) visible")
                    continue
                }
                XCTAssertTrue(owner.window(withID: host.windowID) === state)
                XCTAssertTrue(host.presented === state, "Saved miniaturization alone is not a native sample")
                XCTAssertTrue(state.nsWindow === windows[index])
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
                XCTAssertNotEqual(owner.routingInventory.snapshot.window(withID: state.windowID)?.toolsEnabled, true)
            }
            await tearDown(owner, windows: windows)
        }
    }
}

#if DEBUG
    /// Run through Tests/Diagnostics/run-window-activation.sh on the isolated lab desktop.
    @MainActor
    final class WindowActivationBenchmarkTests: XCTestCase {
        struct Root: View {
            @ObservedObject var host: MainWindowSceneHost
            @ObservedObject var state: WindowState

            var body: some View {
                if host.presented != nil {
                    ContentView(windowState: state)
                        .environmentObject(state)
                        .environment(\.windowIsPresentationVisible, state.isPresentationVisible)
                        .navigationTitle(host.title)
                        .toolbarRole(.automatic)
                }
            }
        }

        private final class HostingView: NSHostingView<Root> {
            var passes: [UInt64]?

            override func layout() {
                passes?.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
                super.layout()
            }
        }

        @MainActor
        private struct Scene {
            let window: NSWindow
            let host: MainWindowSceneHost
            let workspace: WorkspaceModel

            func draft() async -> String? {
                guard let tab = workspace.activeComposeTabID,
                      let viewModel = host.readyState?.agentModeViewModel
                else { return nil }
                return await AgentSessionActor.run { viewModel.test_drafts.text(for: tab) }
            }
        }

        private var targetWindowID: CGWindowID?

        private var scenes: [Scene] = []
        private let marker = "WWWW "

        func testWindowActivation() async throws {
            guard let cell = try WindowActivationCell.admitted(ProcessInfo.processInfo.environment) else {
                throw XCTSkip("Dedicated window activation lab only")
            }
            try WindowActivationCell.requireLab()
            guard rp_test_sandbox_preflight_passed(),
                  rp_test_is_isolated_defaults(Unmanaged.passUnretained(UserDefaults.standard).toOpaque()),
                  UserDefaults.standard.object(forKey: MCPFilesystemIdentity.current.customStoragePreferenceKey) == nil else { throw WindowActivationFailure.isolation }
            let sandbox = try WorkspaceTestProcessSandbox.validate()
            let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            let isolated = AppProfileLocations(
                identity: .repoPromptCE(.debug),
                homeDirectory: sandbox.appendingPathComponent("home"),
                releaseCustomStorageRoots: []
            )
            try WindowActivationCell.requirePrivateRoot(sandbox, temporary: temporary, profile: isolated.applicationSupportRoot)
            try isolated.validateMetadataURL(isolated.applicationSupportRoot, within: isolated.homeDirectory)
            guard SecureKeyValueStorageFactory.defaultBackend() is EphemeralSecureKeyValueStore else {
                throw WindowActivationFailure.isolation
            }
            _ = try WindowActivationDriver(preflight: true)
            try checkProcessProfile(isolated)
            let nonce = UUID().uuidString
            let home = temporary.appendingPathComponent(nonce, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: home)) }
            let locations = AppProfileLocations(
                identity: .repoPromptCE(.debug),
                homeDirectory: home,
                profileName: nonce,
                releaseCustomStorageRoots: []
            )
            let root = locations.applicationSupportRoot
            try locations.validateMetadataURL(root, within: home)
            let policy = AppMetadataPathPolicy(locations: locations, roots: [root])
            try policy.validate(locations.workspaceRoot)
            let storage = WorkspaceFixtureStorage(root: locations.workspaceRoot)
            let runtime = MCPDomainRuntime(configuration: .init(
                mode: .app, profileIdentifier: nonce, storageDirectory: root, workspaceStorageDirectory: locations.workspaceRoot,
                eventDirectory: root.appendingPathComponent("Events"), temporaryDirectory: root.appendingPathComponent("Temp"),
                externalReloadInterval: nil, metadataPathPolicy: policy
            ))
            try await cleaningUp({
                _ = await runtime.shutdown()
                await storage.remove()
            }) {
                try await runtime.start()
                try await run(cell, runtime: runtime, storage: storage)
            }
        }

        /// AppProfileLocations.current normally reads named release domains even with
        /// isolated standard preferences. Initialize it once with no external roots.
        private func checkProcessProfile(_ expected: AppProfileLocations) throws {
            guard let method = class_getInstanceMethod(type(of: UserDefaults.standard), #selector(UserDefaults.persistentDomain(forName:)))
            else { throw WindowActivationFailure.isolation }
            let empty: @convention(block) (AnyObject, NSString) -> NSDictionary? = { _, _ in nil }
            let replacement = imp_implementationWithBlock(empty)
            let previous = method_setImplementation(method, replacement)
            defer {
                method_setImplementation(method, previous)
                imp_removeBlock(replacement)
            }
            let profile = AppProfileLocations.current
            guard profile.identity == expected.identity,
                  profile.homeDirectory.resolvingSymlinksInPath().path == expected.homeDirectory.path,
                  !AppLaunchConfiguration.current.forcesMCPAutoStart, !AppLaunchConfiguration.current.isUITestSession
            else {
                throw WindowActivationFailure.isolation
            }
        }

        private func cleaningUp(_ cleanup: () async -> Void, operation: () async throws -> Void) async throws {
            do { try await operation() } catch {
                await cleanup()
                throw error
            }
            await cleanup()
        }

        private func run(_ cell: WindowActivationCell, runtime: MCPDomainRuntime, storage: WorkspaceFixtureStorage) async throws {
            let app = NSApplication.shared
            let previousPolicy = app.activationPolicy()
            let previousTabbing = NSWindow.allowsAutomaticWindowTabbing
            guard app.delegate == nil, app.windows.allSatisfy({ !$0.isVisible }), app.setActivationPolicy(.regular) else {
                throw WindowActivationFailure.lab
            }
            let settings = GlobalSettingsStore.shared
            let previousMCP = settings.scalarPreferences.mcp
            let log = StartupPhaseLogTests.Recorder(ticks: [1])
            defer {
                log.resetLifecycleTrace()
                ContentViewToolbarContent.omitToolbarForTesting = false
                WindowState.omitTitlebarAccessoryForTesting = false
                settings.updateScalarPreferences(commit: false) { $0.mcp = previousMCP }
                NSWindow.allowsAutomaticWindowTabbing = previousTabbing
                app.setActivationPolicy(previousPolicy)
            }
            settings.setMCPAutoStart(false, commit: false)
            NSWindow.allowsAutomaticWindowTabbing = false
            ContentViewToolbarContent.omitToolbarForTesting = cell.contrast == "toolbar" || cell.contrast == "both"
            WindowState.omitTitlebarAccessoryForTesting = cell.contrast == "accessory" || cell.contrast == "both"
            if cell.contrast != "probes-off" { log.installLifecycleTrace() }
            app.finishLaunching()
            app.activate()
            let owner = WindowStatesManager.makeForTesting(windowSessionFileURL: runtime.configuration.storageDirectory.appendingPathComponent("Windows.json"))
            try await AppDomainRuntimeComposition.shared.withRuntimeForTesting(runtime) {
                try await cleaningUp({ await self.closeScenes(owner) }) {
                    do {
                        try await prepareScenes(cell, owner: owner, runtime: runtime, storage: storage, log: log)
                    } catch {
                        try recordCensus(log, failure: error as? WindowActivationFailure ?? .topology)
                        throw error
                    }
                    try recordCensus(log)
                    if !cell.preflight { try await measure(cell) }
                }
            }
        }

        private func prepareScenes(
            _ cell: WindowActivationCell,
            owner: WindowStatesManager,
            runtime: MCPDomainRuntime,
            storage: WorkspaceFixtureStorage,
            log: StartupPhaseLogTests.Recorder
        ) async throws {
            let policy = try XCTUnwrap(runtime.configuration.metadataPathPolicy)
            let authority = DomainWorkspaceAuthorityClient(store: runtime.workspaceStore, windowID: 101)
            for index in 0 ..< cell.count {
                let tab = ComposeTabState(name: "Bench")
                let workspace = storage.isolate(WorkspaceModel(name: "Bench \(index)", repoPaths: [], composeTabs: [tab], activeComposeTabID: tab.id))
                let url = try CanonicalSavedWorkspaceFixture.documentURL(for: workspace)
                try policy.validate(url)
                guard !workspace.isEphemeral, try await authority.create(workspace, fileURL: url).disposition == .applied else {
                    throw WindowActivationFailure.isolation
                }
                let key = UUID()
                let host = MainWindowSceneHost(sceneSample: .init(initial: key, stateInitial: key), windowStatesManager: owner)
                host.automaticProviderModelDiscoveryEnabledForTesting = false
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 1100, height: 760),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                window.isReleasedWhenClosed = false
                scenes.append(Scene(window: window, host: host, workspace: workspace))
                window.tabbingMode = .disallowed
                window.center()
                if index == 0 { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
                if index == cell.targetIndex {
                    try await WindowActivationDriver.wait(failure: .windowMapping) {
                        self.targetWindowID = self.windowServerID(window)
                        return self.targetWindowID != nil
                    }
                }
                if index > 0 { try await minimize(window) }
            }
            for (index, scene) in scenes.enumerated() {
                let host = scene.host
                let window = scene.window
                host.attachWindow(window)
                host.receiveScene(.constant(host.sceneSample?.observedKey), attached: true)
                if !cell.fresh {
                    host.requestContent()
                }
                let state = try XCTUnwrap(host.readyState)
                let manager = state.workspaceManager
                await manager.awaitInitialized()
                try await WindowActivationDriver.wait { manager.workspace(withID: scene.workspace.id) != nil }
                guard await manager.requestWorkspaceSwitch(to: scene.workspace, silent: true) == .switched,
                      await state.agentModeViewModel.awaitWorkspaceRuntimeAdoption(expectedWorkspaceID: scene.workspace.id)
                else {
                    throw WindowActivationFailure.topology
                }
                let view = HostingView(rootView: Root(host: host, state: state))
                window.contentView = view
                window.setContentSize(NSSize(width: 1100, height: 760))
                // The only forced pass, identical for both controls. Never reveal a hidden view to realize it.
                view.layoutSubtreeIfNeeded()
                window.tabbingMode = .disallowed
                window.isRestorable = false
                guard host.awaitsFirstShow == (cell.fresh && index > 0) else { throw WindowActivationFailure.placement }
            }
            let drawn = scenes.filter { !$0.host.awaitsFirstShow }
            for scene in drawn {
                try await WindowActivationDriver.wait(failure: .sidebar) { scene.host.presented?.agentModeViewModel.isAgentModeActive == true }
                try await WindowActivationDriver.wait(failure: .detail) { self.editor(in: scene.window.contentView) != nil }
            }
            try await WindowActivationDriver.wait(failure: .chrome) { drawn.allSatisfy(self.chromeMatches) }
            if cell.contrast != "probes-off" {
                try validateInitialRealization(cell, log: log)
            }
            if cell.visited || cell.reveal {
                for (index, scene) in scenes.enumerated() where index > 0 && (cell.visited || index == cell.targetIndex) {
                    scene.window.deminiaturize(nil)
                    scene.window.makeKeyAndOrderFront(nil)
                    try await WindowActivationDriver.wait(failure: .detail) {
                        scene.window.isKeyWindow && self.editor(in: scene.window.contentView) != nil
                    }
                    if cell.visited { try await minimize(scene.window) }
                }
            }
            let target = scenes[cell.targetIndex].window
            target.makeKeyAndOrderFront(nil)
            try await WindowActivationDriver.wait { target.isKeyWindow && NSApp.isActive }
            guard targetWindowID != nil, windowServerID(target) == targetWindowID else { throw WindowActivationFailure.windowMapping }
            guard owner.allWindows.count == cell.count,
                  scenes.count(where: { $0.host.awaitsFirstShow }) == cell.deferredCount else { throw WindowActivationFailure.topology }
            for (index, scene) in scenes.enumerated() {
                let host = scene.host
                let currentDraft = await scene.draft()
                guard let state = host.readyState, state.nsWindow === scene.window, host.materializationCount == 1,
                      state.workspaceManager.activeWorkspaceID == scene.workspace.id, state.promptManager.activeComposeTabID == scene.workspace.activeComposeTabID,
                      !state.mcpServer.windowToolsAreRequested, scene.window.isMiniaturized == (index > 0 && index != cell.targetIndex),
                      currentDraft == "", scene.window.tabbingMode == .disallowed,
                      (scene.window.tabbedWindows?.count ?? 0) <= 1, host.awaitsFirstShow || chromeMatches(scene),
                      (editor(in: scene.window.contentView) == nil) == host.awaitsFirstShow else { throw WindowActivationFailure.topology }
            }
        }

        private func validateInitialRealization(_ cell: WindowActivationCell, log: StartupPhaseLogTests.Recorder) throws {
            let presentations = Dictionary(grouping: log.events("present")) { $0["window"] }
            let creations = Dictionary(grouping: log.events("created")) { $0["window"] }
            let attachments = Dictionary(grouping: log.events("attached")) { $0["window"] }
            for (index, scene) in scenes.enumerated() {
                let id = scene.host.windowID
                let hidden = index > 0
                let deferred = hidden && cell.fresh
                guard scene.host.pendingRestorePlacement == nil, scene.host.state?.pendingRestorePlacement == nil,
                      !scene.host.awaitingNativeTabs, presentations[id]?.count == 1, let first = presentations[id]?.first,
                      first["native"] == scene.window.windowNumber, first["pending"] == 0, first["bound"] == 1,
                      first["deferred"] == (hidden ? 1 : 0), first["mini"] == (hidden ? 1 : 0), scene.host.awaitsFirstShow == deferred,
                      scene.host.materializationCount == 1, scene.window.isMiniaturized == hidden else { throw WindowActivationFailure.placement }
                let mounted = Set((attachments[id] ?? []).filter { $0["native"] == scene.window.windowNumber }.compactMap { $0["mount"] })
                let views = creations[id] ?? []
                let branches = views.filter { mounted.contains($0["mount"] ?? -1) }.compactMap { $0["branch"] }
                guard branches.count(where: { $0 == AgentColumnWitness.Branch.sidebar.rawValue }) == (deferred ? 0 : 1) else { throw WindowActivationFailure.sidebar }
                guard views.count == (deferred ? 0 : 2),
                      branches.count(where: { $0 == AgentColumnWitness.Branch.detail.rawValue }) == (deferred ? 0 : 1)
                else {
                    throw WindowActivationFailure.detail
                }
            }
            guard log.events("dismantled").isEmpty, log.events("deminiaturized").isEmpty else { throw WindowActivationFailure.placement }
        }

        /// Keep the census outside the timed path. Never read UI labels, draft strings or workspace names here.
        private func recordCensus(_ log: StartupPhaseLogTests.Recorder, failure: WindowActivationFailure? = nil) throws {
            let created = log.events("created")
            func observed(_ count: Int) -> Any {
                if StartupPhaseLog.tracesWindowLifecycle { return count }
                return NSNull()
            }
            let evidence: [String: Any] = [
                "scene": "hosted", "isolated": true, "live": scenes.compactMap(\.host.readyState).count,
                "eligible": observed(log.events("present").count(where: { $0["deferred"] == 1 })),
                "sidebars": observed(created.count(where: { $0["branch"] == AgentColumnWitness.Branch.sidebar.rawValue })),
                "details": observed(created.count(where: { $0["branch"] == AgentColumnWitness.Branch.detail.rawValue })),
                "sparkle_substitute": SparkleUpdaterManager.shared == nil, "toolbar_substitute": ContentViewToolbarContent.omitToolbarForTesting,
                "accessory_substitute": WindowState.omitTitlebarAccessoryForTesting, "windows": scenes.map { chrome($0.window) },
                "failure": failure?.rawValue ?? 0, "predicate": failure.map { String(describing: $0) } ?? "passed"
            ]
            try print("RPCE_WINDOW57_CENSUS " + String(decoding: JSONSerialization.data(withJSONObject: evidence), as: UTF8.self))
        }

        private func chrome(_ window: NSWindow) -> [String: Any] {
            func name(_ object: AnyObject?) -> String {
                guard let object else { return "" }
                return String(describing: type(of: object)).prefix { $0 != "<" }.description
            }
            func hasTitle(_ view: NSView) -> Bool {
                view is AgentChatOptionsButton || view.accessibilityIdentifier() == "AgentChatTitle" || view.subviews.contains(where: hasTitle)
            }
            let toolbar = window.toolbar
            let items: [[String: Any]] = (toolbar?.items ?? []).map { item in
                let centered = toolbar?.centeredItemIdentifiers.contains(item.itemIdentifier) == true
                return [
                    "id": item.itemIdentifier.rawValue,
                    "class": name(item),
                    "view": name(item.view),
                    "placement": centered ? "principal" : (item.isNavigational ? "navigation" : "automatic"),
                    "title": item.view.map(hasTitle) ?? false
                ]
            }
            let accessories: [[String: Any]] = window.titlebarAccessoryViewControllers.map {
                ["class": name($0), "layout": $0.layoutAttribute.rawValue]
            }
            return [
                "identifier": toolbar?.identifier ?? "",
                "class": name(toolbar),
                "visible": toolbar?.isVisible == true,
                "count": items.count,
                "items": items,
                "accessories": accessories
            ]
        }

        /// NSWindow's number must name this process's real normal-layer surface before going to the Dock.
        private func windowServerID(_ window: NSWindow) -> CGWindowID? {
            guard let id = CGWindowID(exactly: window.windowNumber), id != kCGNullWindowID,
                  let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]], rows.count == 1,
                  let row = rows.first, row[kCGWindowNumber as String] as? CGWindowID == id,
                  row[kCGWindowOwnerPID as String] as? pid_t == getpid(), row[kCGWindowLayer as String] as? Int == 0,
                  row[kCGWindowIsOnscreen as String] as? Bool == true else { return nil }
            return id
        }

        private func chromeMatches(_ scene: Scene) -> Bool {
            let hasToolbar = scene.window.toolbar?.items.isEmpty == false
            let accessory = scene.host.presented?.agentTitlebarAccessory
            let attached = scene.window.titlebarAccessoryViewControllers.contains { $0 === accessory }
            return hasToolbar != ContentViewToolbarContent.omitToolbarForTesting && attached != WindowState.omitTitlebarAccessoryForTesting
        }

        private func editor(in view: NSView?) -> MentionTextView? {
            guard let view else { return nil }
            if let field = view as? MentionTextView, field.isEditable { return field }
            for child in view.subviews {
                if let field = editor(in: child) { return field }
            }
            return nil
        }

        private func minimize(_ window: NSWindow) async throws {
            window.miniaturize(nil)
            try await WindowActivationDriver.wait(failure: .placement) {
                window.isMiniaturized && !window.isKeyWindow && !window.isMainWindow && !window.isVisible && !window.occlusionState.contains(.visible)
            }
        }

        private func measure(_ cell: WindowActivationCell) async throws {
            let scene = scenes[cell.targetIndex]
            let target = scene.window
            let field = try XCTUnwrap(editor(in: target.contentView))
            guard let targetWindowID, windowServerID(target) == targetWindowID else { throw WindowActivationFailure.windowMapping }
            guard field.string.isEmpty, target.makeFirstResponder(field) else { throw WindowActivationFailure.input }
            let end = marker.utf16.count
            let glyph = NSRange(location: end, length: 1)
            field.insertText(marker + "m", replacementRange: field.selectedRange())
            func caret(_ location: Int) -> NSRect {
                field.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)
            }
            let first = caret(0), left = caret(end), right = caret(end + 1)
            let crop = first.union(right).insetBy(dx: -4, dy: -4).integral
            guard first.height > 0, left.minX > first.minX, right.minX > left.minX,
                  target.frame.contains(crop), target.screen?.visibleFrame.contains(crop) == true else { throw WindowActivationFailure.frame }
            field.insertText("", replacementRange: glyph)
            guard field.string == marker else { throw WindowActivationFailure.input }
            let driver = try WindowActivationDriver()
            defer { XCTAssertNoThrow(try driver.stop()) }
            // The helper learns both real rendered templates outside the measured switches.
            _ = try await driver.exchange("start", values: [
                "window": Int(targetWindowID), "x": Int(crop.minX), "y": Int(crop.minY), "width": Int(crop.width), "height": Int(crop.height),
                "left": Int((left.minX - crop.minX) * 2), "right": Int((right.minX - crop.minX) * 2)
            ])
            let calibration = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            field.insertText("m", replacementRange: NSRange(location: end, length: 0))
            _ = try await driver.exchange("glyph", since: calibration)
            for index in 0 ..< 10 {
                guard field.string == marker + "m", target.firstResponder === field else { throw WindowActivationFailure.input }
                let reset = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                field.insertText("", replacementRange: glyph)
                guard field.string == marker, field.selectedRange() == NSRange(location: end, length: 0) else { throw WindowActivationFailure.input }
                let draftDeadline = DispatchTime.now() + 10
                while await scene.draft() != marker {
                    try Task.checkCancellation()
                    guard DispatchTime.now() < draftDeadline else { throw WindowActivationFailure.draft }
                    if let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.002), inMode: .default, dequeue: true) {
                        NSApp.sendEvent(event)
                    }
                    await Task.yield()
                }
                _ = try await driver.exchange("cover", since: reset)
                try await WindowActivationDriver.wait { !NSApp.isActive }
                if cell.reveal {
                    guard windowServerID(target) == targetWindowID else { throw WindowActivationFailure.windowMapping }
                    try await minimize(target)
                    guard scenes[0].window.isVisible, !scenes[0].window.isMiniaturized else { throw WindowActivationFailure.placement }
                }
                try await trial(index, cell: cell, driver: driver, field: field)
            }
        }

        private func trial(_ index: Int, cell: WindowActivationCell, driver: WindowActivationDriver, field: NSTextView) async throws {
            let scene = scenes[cell.targetIndex]
            let target = scene.window
            let native = try XCTUnwrap(targetWindowID)
            let center = NotificationCenter.default
            let token = Int.random(in: 1 ... Int(Int32.max))
            let views = scenes.compactMap { $0.window.contentView as? HostingView }
            guard views.count == cell.count else { throw WindowActivationFailure.topology }
            let tracing = cell.contrast != "probes-off"
            let trace = tracing ? WorkspaceRevealTrace() : nil
            var sample = WindowActivationSample()
            let observer = try XCTUnwrap(CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, Int.max) { _, _ in
                MainActor.assumeIsolated {
                    let time = DispatchTime.now()
                    sample.waiting = time.uptimeNanoseconds
                    trace?.mark(.activationBeforeWaiting, at: time)
                }
            })
            let will = center.publisher(for: NSApplication.willBecomeActiveNotification).sink { _ in
                trace?.mark(.willActivate)
                if cell.reveal {
                    target.deminiaturize(nil)
                    target.makeKeyAndOrderFront(nil)
                }
            }
            let did = center.publisher(for: NSApplication.didBecomeActiveNotification).sink { _ in
                let time = DispatchTime.now()
                sample.didActivate(at: time.uptimeNanoseconds)
                trace?.mark(.didActivate, at: time)
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
            let change = center.publisher(for: NSText.didChangeNotification).sink { note in
                let time = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                guard (note.object as? NSTextView) === field else {
                    sample.failure = .draft
                    return
                }
                guard sample.accepted == nil, sample.dispatched != nil, field.window === target, target.firstResponder === field,
                      field.string.utf16.elementsEqual((self.marker + "m").utf16)
                else {
                    sample.failure = .input
                    return
                }
                sample.accepted = time
            }
            defer {
                will.cancel()
                did.cancel()
                change.cancel()
                CFRunLoopObserverInvalidate(observer)
                for view in views {
                    view.passes = nil
                }
            }
            let monitor = try XCTUnwrap(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                MainActor.assumeIsolated {
                    let time = DispatchTime.now()
                    guard sample.dispatched == nil, event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Int64(token),
                          event.windowNumber == Int(native), event.window === target, target.isKeyWindow,
                          target.firstResponder === field, event.characters == "m"
                    else {
                        sample.failure = .input
                        return
                    }
                    sample.dispatched = time.uptimeNanoseconds
                    if tracing {
                        WorkspaceRevealTrace.firstInput(
                            window: scene.host.windowID,
                            number: target.windowNumber,
                            timestamp: event.timestamp,
                            at: time
                        )
                    }
                }
                return event
            })
            defer { NSEvent.removeMonitor(monitor) }
            if tracing { for view in views {
                view.passes = []
            } }
            let first = WindowActivationClock.read()
            let reply: WindowActivationReply
            do {
                reply = try await driver.exchange("go", values: ["token": token])
            } catch {
                sample.failure = error as? WindowActivationFailure ?? .driver
                reply = WindowActivationReply(nonce: "", phase: "go", start: nil, posted: nil, expose: nil, visible: nil, glyph: nil, ok: false)
            }
            let last = WindowActivationClock.read()
            if cell.reveal, reply.expose == nil { sample.failure = sample.failure ?? .frame }
            var layouts: [Int]?
            if tracing, let start = reply.start, let end = reply.glyph, start <= end {
                layouts = views.map { view in view.passes?.count(where: { (start ... end).contains($0) }) ?? 0 }
            }
            if !target.isKeyWindow || target.firstResponder !== field || field.window !== target || windowServerID(target) != native {
                sample.failure = sample.failure ?? .windowMapping
            }
            for (ordinal, current) in scenes.enumerated() {
                let expected = ordinal == cell.targetIndex ? marker + "m" : ""
                let currentDraft = await current.draft()
                if currentDraft != expected || (ordinal == cell.targetIndex && field.string != expected) {
                    sample.failure = sample.failure ?? .draft
                }
                if current.host.state?.workspaceManager.activeWorkspaceID != current.workspace.id ||
                    current.host.state?.promptManager.activeComposeTabID != current.workspace.activeComposeTabID ||
                    current.window.isMiniaturized != (ordinal > 0 && ordinal != cell.targetIndex) ||
                    (ordinal == 0 && !current.window.isVisible)
                {
                    sample.failure = sample.failure ?? .topology
                }
            }
            try print(sample.result(trial: index, reply: reply, from: first, to: last, layouts: layouts))
            if let failure = sample.validate(reply, from: first, to: last) { throw failure }
        }

        private func closeScenes(_ owner: WindowStatesManager) async {
            owner.restoreCoordinator.cancelForTermination()
            owner.setTerminatingForTesting(true)
            for scene in scenes.reversed() {
                let host = scene.host
                host.terminate()
                scene.window.contentView = nil
                host.attachWindow(nil)
                scene.window.delegate = nil
                if let state = host.state {
                    owner.unregisterWindowState(state)
                    await state.tearDown()
                } else {
                    owner.unregisterHost(host)
                }
                scene.window.close()
            }
            scenes.removeAll()
        }
    }
#endif

@MainActor
final class AgentSetupTests: XCTestCase {
    func testOnlyOneOf35VisibleWindowsClaimsAndClosureReleasesIt() {
        let coordinator = AgentOnboardingPresentationCoordinator()
        func claim(_ id: Int, visible: Bool = true, busy: Bool = false) -> Bool {
            coordinator.claimSetup(windowID: id, pending: true, visible: visible, empty: true, intent: nil, busy: busy, chooserDue: false)
        }
        XCTAssertFalse(claim(1, visible: false))
        XCTAssertFalse(claim(1, busy: true))
        XCTAssertEqual((1 ... 35).filter { claim($0) }, [1])
        coordinator.releaseSetup(windowID: 35)
        XCTAssertFalse(claim(2))
        coordinator.releaseSetup(windowID: 1)
        XCTAssertTrue(claim(2))
        XCTAssertFalse(claim(1))
    }

    func testVisibleWindowBlockedOnlyByRestoreGetsAnotherClaimAfterLoading() {
        let restore = WindowRestoreCoordinator()
        let coordinator = AgentOnboardingPresentationCoordinator()
        func attempt() {
            _ = coordinator.claimSetup(
                windowID: 7,
                pending: true,
                visible: true,
                empty: true,
                intent: nil,
                busy: restore.isLoadingSnapshot,
                chooserDue: false
            )
        }
        restore.beginLoading()
        let retry = restore.snapshotDidLoad.sink { attempt() }
        attempt()
        XCTAssertNil(coordinator.setupWindowID)
        restore.finishLoading(entries: [])
        withExtendedLifetime(retry) { XCTAssertEqual(coordinator.setupWindowID, 7) }
    }

    func testExplicitDestinationsAndImportsWinAndManualReturnNeverRequiresPending() {
        let coordinator = AgentOnboardingPresentationCoordinator()
        func claim(_ intent: MainWindowOpenIntent? = nil, pending: Bool = true, empty: Bool = true, chooser: Bool = false, manual: Bool = false) -> Bool {
            coordinator.claimSetup(windowID: 1, pending: pending, visible: true, empty: empty, intent: intent, busy: false, chooserDue: chooser, manual: manual)
        }
        XCTAssertFalse(claim(.mcp(requestID: UUID())))
        XCTAssertFalse(claim(.restore(slotID: UUID())))
        XCTAssertFalse(claim(.nativeRestored))
        XCTAssertFalse(claim(chooser: true))
        XCTAssertFalse(claim(empty: false))
        XCTAssertFalse(claim(pending: false))
        coordinator.noteExplicitDestination()
        XCTAssertFalse(claim(.empty))
        XCTAssertFalse(claim(empty: false, manual: true))
        XCTAssertTrue(claim(pending: false, manual: true))
    }

    func testClosingDuringSkipCannotRedirectAnotherHostAndFailureCanRetry() async throws {
        let coordinator = AgentOnboardingPresentationCoordinator()
        func claim(_ id: Int) -> Bool {
            coordinator.claimSetup(windowID: id, pending: true, visible: true, empty: true, intent: .empty, busy: false, chooserDue: false)
        }
        XCTAssertTrue(claim(1))
        do {
            _ = try await coordinator.finish(windowID: 1) { throw CocoaError(.fileWriteNoPermission) }
            XCTFail("The save failure must reach the page")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        XCTAssertEqual(coordinator.setupWindowID, 1)
        let shouldRoute = try await coordinator.finish(windowID: 1) {
            coordinator.releaseSetup(windowID: 1)
            XCTAssertFalse(claim(2))
            return true
        }
        XCTAssertFalse(shouldRoute)
        XCTAssertTrue(claim(2))
        let stale = try await coordinator.finish(windowID: 1) {
            XCTFail("An old host cannot acknowledge Setup")
            return true
        }
        XCTAssertFalse(stale)
    }

    private final class ModelDefaults: UserDefaults, @unchecked Sendable {
        var models: [String: String] = [:]
        override func dictionary(forKey key: String) -> [String: Any]? {
            key == AgentModeViewModel.lastUsedModelsByAgentKey ? models : nil
        }
    }

    func testReturningFromProvidersRequiresLiveVerificationAndInvalidatesAnOldAccount() throws {
        let keys = KeyManager(secureService: SecureKeysService(secureStorage: TestSecureStorageBackend()))
        let settings = APISettingsViewModel(
            aiQueriesService: AIQueriesService(keyManager: keys), keyManager: keys, loadStoredDataOnInit: false,
            codexSessionFence: CodexManagedSessionFence(), antigravityRuntimeInstalledProvider: { false },
            antigravityCLIInstalledProvider: { false }, devinRuntimeInstalledProvider: { false }
        )
        defer { settings.prepareForWindowClose() }
        settings.openAIApiKey = "fixture"
        settings.isOpenAIKeyValid = true
        settings.isCodexConnected = true
        settings.setCodexConnectionPhase(.connected(resolvedExecutable: nil))
        settings.refreshAgentAvailability()
        XCTAssertTrue(settings.setupProviders.isEmpty, "A key and cached CLI hint do not verify an agent")
        settings.setManagedCodexAccount(.init(accountID: "A"))
        settings.setContextBuilderProviderVerified(.codexExec, verified: true)
        XCTAssertEqual(settings.setupProviders, [.codexExec])
        let defaults = try XCTUnwrap(ModelDefaults(suiteName: "setup-models-\(UUID())"))
        let model = AgentModeViewModel.freshComposerSelection(defaults: defaults, availability: settings.agentAvailability, preferredAgent: .codexExec)
        let target = try XCTUnwrap(settings.setupTarget(for: model, defaults: defaults))
        defaults.models[AgentProviderKind.claudeCode.rawValue] = "other"
        XCTAssertTrue(settings.isCurrentSetupTarget(target, defaults: defaults))
        defaults.models[AgentProviderKind.codexExec.rawValue] = "new-choice"
        XCTAssertFalse(settings.isCurrentSetupTarget(target, defaults: defaults), "Changing the selected model invalidates an open picker")
        defaults.models.removeAll()
        XCTAssertTrue(settings.isCurrentSetupTarget(target, defaults: defaults))
        settings.setManagedCodexAccount(.init(accountID: "B"))
        settings.setManagedCodexAccount(.init(accountID: "A"))
        XCTAssertFalse(settings.isCurrentSetupTarget(target, defaults: defaults))
        settings.setCodexConnectionPhase(.authRequired(message: "expired"))
        XCTAssertTrue(settings.setupProviders.isEmpty)
    }
}
