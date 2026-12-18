import AppKit
import Combine
import RepoPromptSettingsCore
import SwiftUI

/// The native scene outlives binding reconciliation and owns at most one workspace.
@MainActor
final class MainWindowSceneHost: ObservableObject {
    let windowID: Int
    weak var windowStatesManager: WindowStatesManager?
    let sceneSample: WindowRestoreCoordinator.SceneSample?
    private(set) var sceneID: UUID
    private(set) var openIntent: MainWindowOpenIntent?
    private(set) var state: WindowState?
    @Published private(set) var presented: WindowState?
    @Published private(set) var title = WindowTitleFormatter.defaultTitle
    private var titleObservation: AnyCancellable?
    private var proxy: InterceptingWindowDelegateProxy?
    weak var nsWindow: NSWindow?
    var pendingRestorePlacement: WindowRestorePlacementPlanner.Placement?
    var restoredTabOrderIndex: Int?
    private var closing = false
    var isClosing: Bool {
        closing || state?.isClosing == true
    }

    var sceneBinding: Binding<UUID?>?
    @Published private(set) var sceneReady = false
    @Published var sceneBlocked = false
    weak var decodedWindow: NSWindow?
    weak var retiringWindow: NSWindow?
    var retirementKey: UUID?
    var retirementCommitted = false
    var sceneInteracted = false

    let allowsDormancy: Bool
    private(set) var readyState: WindowState?
    private var initialToolsRegistration: Task<Void, Never>?
    private var tabAssembly: AnyCancellable?
    private(set) var awaitingNativeTabs = false
    private var nativeEvents: AnyCancellable?
    private var revealed = false
    private var waking = false
    private var factory: Task<Void, Never>?
    private(set) var discardedStateTeardown: Task<Void, Never>?
    #if DEBUG
        private(set) var materializationCount = 0
    #endif
    private struct Demand {
        let reveal: Bool
        let interactive: Bool
        let authorized: @MainActor () -> Bool
        let reply: CheckedContinuation<WindowState?, Never>
        let expiry: Task<Void, Never>
    }

    @Published private(set) var wakeDelayed = false
    private var demands: [UUID: Demand] = [:]

    init(sceneSample: WindowRestoreCoordinator.SceneSample, windowStatesManager: WindowStatesManager? = nil, allowsDormancy: Bool = false) {
        self.allowsDormancy = allowsDormancy
        windowID = WindowState.allocateWindowID()
        self.sceneSample = sceneSample
        self.windowStatesManager = windowStatesManager ?? .shared
        sceneID = UUID()
    }

    init(state: WindowState) {
        allowsDormancy = false
        readyState = state
        windowID = state.windowID
        windowStatesManager = state.windowStatesManager
        sceneSample = state.sceneSample
        sceneID = state.sceneID
        openIntent = state.openIntent
        nsWindow = state.nsWindow
        self.state = state
        sceneReady = true
        presented = state
    }

    private func installProxy(_ window: NSWindow) {
        if proxy == nil {
            proxy = InterceptingWindowDelegateProxy(host: self, forwardedDelegate: window.delegate)
        }
        proxy?.install(on: window)
    }

    func attachWindow(_ window: NSWindow?) {
        guard window == nil || !isClosing else { return }
        nativeEvents = nil
        tabAssembly = nil
        nsWindow = window
        if window == nil {
            proxy?.install(on: nil)
            withdrawIfIdle()
        }
        if let window {
            if awaitingNativeTabs { observeTabAssembly() }
            observeNativeEvents(window)
            observeSceneMove(window)
            installProxy(window)
            configureWindowChrome(for: window)
        }
        state?.attachWindow(window)
    }

    func shouldClose(_ sender: NSWindow, forwarding: () -> Bool) -> Bool {
        let retiring = retiringWindow === sender
        guard !retiring || canRetireScene, forwarding(), !retiring || canRetireScene,
              state == nil, nsWindow == nil || nsWindow === sender else { return false }
        retirementCommitted = retiring
        closing = true
        return true
    }

    func closeShell() {
        closing = true
        terminate()
        sceneBinding = nil
        guard let manager = windowStatesManager, !manager.isTerminating else { return }
        if !retirementCommitted { manager.markWindowAsExplicitlyClosing(windowID: windowID) }
        manager.unregisterHost(self)
    }

    func materialize(_ manager: WindowStatesManager, alreadyClaimed: Bool = false) {
        guard state == nil, !isClosing, !manager.isTerminating else { return }
        let state = WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            openRequestID: sceneID,
            sceneHost: self
        )
        self.state = state
        #if DEBUG
            materializationCount += 1
        #endif
        proxy?.windowState = state
        state.windowDelegateProxy = proxy
        state.pendingRestorePlacement = pendingRestorePlacement
        state.restoredTabOrderIndex = restoredTabOrderIndex
        state.attachWindow(nsWindow)
        if !waking {
            publish(state, manager: manager, claimed: alreadyClaimed, reveal: true)
        }
    }

    private func publish(_ state: WindowState, manager: WindowStatesManager, claimed: Bool, reveal: Bool) {
        guard readyState == nil, !isClosing, !manager.isTerminating else { return }
        readyState = state
        manager.registerWindowState(state, host: self, alreadyClaimed: claimed)
        sceneID = state.sceneID
        guard !isClosing, !manager.isTerminating else { return }
        // Never unmount the Agent route on hide, tab switches or re-minimization.
        if reveal { present(state) }
        titleObservation = state.$displayedWindowTitle.removeDuplicates().sink { [weak self] in self?.title = $0 }
        #if DEBUG
            if AppLaunchConfiguration.current.forcesMCPAutoStart, (savedEntry ?? state.restoreLifetime.protectedEntry)?.mcpToolsEnabled != false {
                state.setupMCPAutoStart()
            }
        #endif
        let server = state.mcpServer
        let preference = (savedEntry ?? state.restoreLifetime.protectedEntry)?.mcpToolsEnabled
        if preference ?? GlobalSettingsStore.shared.mcpAutoStart() {
            initialToolsRegistration = Task { [weak self] in
                guard let self, !isClosing, !manager.isTerminating, !Task.isCancelled,
                      server.toolRegistrationIntentGeneration == 0 else { return }
                _ = await server.setWindowToolsEnabled(true, publishesRequestChange: false)
            }
        }
    }

    func observeSceneMove(_ window: NSWindow) {
        guard let sample = sceneSample, !isClosing, !sceneReady else { return }
        if !sample.moved {
            sample.moved = true
            windowStatesManager?.registerHost(self)
            windowStatesManager?.restoreCoordinator.observeScene(sample, windowID: windowID) { [weak self] in
                self?.reconcileScene()
            }
        }
        // Install before the debounced attachment so a native decode can be witnessed.
        installProxy(window)
    }

    func receiveScene(_ binding: Binding<UUID?>, attached: Bool = false) {
        guard let sample = sceneSample, !isClosing else { return }
        let key = binding.wrappedValue
        let previous = sample.observedKey
        if attached, !sample.attached {
            sample.attached = true
            StartupPhaseLog.mark(.windowAttached, window: windowID)
            sample.attachment = key
        }
        if sceneReady {
            if key != sceneID { sample.changed = true }
            windowStatesManager?.restoreCoordinator.didSynchronize(windowID, matches: key == sceneID)
            return
        }
        if let key {
            if let previous, previous != key {
                sample.changed = true
            }
            sample.external = key
        }
        sceneBinding = binding
        reconcileScene()
    }

    func reconcileScene(adopt: Bool = false) {
        guard let manager = windowStatesManager, !manager.isTerminating, !isClosing, !sceneReady,
              let sample = sceneSample, sample.attached, let binding = sceneBinding, let window = nsWindow else { return }
        let coordinator = manager.restoreCoordinator
        let current = binding.wrappedValue
        let key = current ?? sample.observedKey
        let opener = AppWindowOpener.shared
        let issued = key.flatMap { opener.pendingIntent(for: $0) }
        sample.issued = issued
        // An anonymous candidate needs a witnessed decode for this exact NSWindow.
        let decision: WindowRestoreCoordinator.SceneDecision = if adopt {
            .ordinary
        } else if sample.conflicts(with: key) {
            .blocked
        } else {
            coordinator.sceneDecision(windowID: windowID, key: key, decoded: decodedWindow === window, issued: issued)
        }
        if decision == .launch || decision == .retire,
           sceneInteracted || window.attachedSheet != nil
        {
            sceneBlocked = true
            return
        }
        switch decision {
        case .wait: return
        case .blocked:
            sceneBlocked = true
            return
        case .retire:
            guard !sample.retirementRefused, retiringWindow == nil else { return }
            retiringWindow = window
            // The binding may still be nil when an earlier observation supplied the identity.
            retirementKey = current
            sample.retirementIdentity = key
            guard canRetireScene else {
                refuseSceneRetirement()
                return
            }
            coordinator.beginRetirement(windowID, lastPresenter: manager.allWindows.isEmpty)
            window.performClose(nil)
            if !isClosing, retiringWindow != nil { refuseSceneRetirement() }
            return
        case .exact, .ordinary, .launch: break
        }

        retiringWindow = nil
        let intent: MainWindowOpenIntent? = if adopt {
            .empty
        } else if decision == .launch {
            nil
        } else {
            opener.claimPendingIntent(for: key) ?? .empty
        }
        coordinator.willSynchronize(windowID)
        coordinator.resolveScene(windowID, issued: issued)
        if !adopt, let key { sceneID = key }
        openIntent = intent
        sceneBinding = nil
        sceneReady = true
        let claimFirst: Bool = switch intent {
        case .nativeRestored, .restore: allowsDormancy
        default: false
        }
        if !claimFirst || !coordinator.windowRegistered(windowID: windowID, intent: intent, sceneID: sceneID) {
            materialize(manager)
        }
        opener.mainWindowRegistered()
        guard !isClosing else { return }
        guard current != sceneID else {
            coordinator.didSynchronize(windowID, matches: true)
            return
        }
        Task { @MainActor [weak self, weak window] in
            guard let self, !isClosing, !manager.isTerminating else { return }
            guard let window, nsWindow === window, !coordinator.hasCompetingScene(for: sceneID, excluding: windowID) else {
                coordinator.didSynchronize(windowID, matches: false)
                return
            }
            if binding.wrappedValue == current {
                binding.wrappedValue = sceneID
                window.invalidateRestorableState()
            }
            coordinator.didSynchronize(windowID, matches: binding.wrappedValue == sceneID)
        }
    }

    func refuseSceneRetirement() {
        retiringWindow = nil
        sceneBlocked = true
        sceneSample?.retirementRefused = true
        windowStatesManager?.restoreCoordinator.noteCloseRefusal(windowID)
    }

    var canRetireScene: Bool {
        guard let window = retiringWindow, window === nsWindow, !sceneReady, !sceneInteracted,
              let sceneBinding, let sceneSample, sceneBinding.wrappedValue == retirementKey,
              !sceneSample.conflicts(with: sceneSample.retirementIdentity), !isClosing,
              windowStatesManager?.isTerminating == false, window.attachedSheet == nil
        else { return false }
        return state == nil
    }

    var savedEntry: WindowSessionEntry? {
        windowStatesManager?.restoreCoordinator.savedEntry(windowID: windowID)
    }

    var isDormant: Bool {
        readyState == nil && sceneReady && !isClosing && savedEntry != nil
    }

    func shouldDefer(_ entry: WindowSessionEntry) -> Bool {
        guard allowsDormancy, state == nil, !isClosing, !revealed, !sceneInteracted,
              entry.workspaceID != nil, !entry.isEphemeral, !entry.isSystemWorkspace, let window = nsWindow else { return false }
        if case .restore = openIntent { return entry.isMiniaturized == true }
        let selected = window.tabGroup?.selectedWindow ?? window
        if selected.isMiniaturized || window.isMiniaturized { return true }
        return entry.isMiniaturized == true && !selected.isVisible && !selected.isKeyWindow
    }

    func acceptDormant(_ entry: WindowSessionEntry, placement: WindowRestorePlacementPlanner.Placement) -> Bool {
        guard shouldDefer(entry) else { return false }
        if let key = entry.sceneID, windowStatesManager?.restoreCoordinator.isOriginalKey(key) == true {
            sceneID = key
        }
        if let name = entry.workspaceName {
            title = name + (entry.workspaceInstanceNumber.flatMap { $0 > 1 ? " (\($0))" : nil } ?? "")
        }
        if openIntent == .nativeRestored {
            restoreNativeTabs(entry, placement: placement)
        } else {
            applyRestorePlacement(placement)
        }
        return true
    }

    func restoreNativeTabs(_ entry: WindowSessionEntry, placement: WindowRestorePlacementPlanner.Placement) {
        placementOwner.restoredTabOrderIndex = placement.tabOrderIndex
        if entry.tabGroup != nil { observeTabAssembly() }
    }

    /// After the first real group, a missing sibling means detachment, not pending restoration.
    private func observeTabAssembly() {
        awaitingNativeTabs = true
        guard let window = nsWindow else { return }
        // AppKit can report the join only through the group's membership on the original window.
        tabAssembly = window.publisher(for: \.tabbedWindows)
            .merge(with: window.publisher(for: \.tabGroup?.windows))
            .first { ($0?.count ?? 0) > 1 }
            .sink { [weak self] _ in self?.awaitingNativeTabs = false }
    }

    private func observeNativeEvents(_ window: NSWindow) {
        guard allowsDormancy, presented == nil else { return }
        let names = [
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didChangeOcclusionStateNotification
        ]
        nativeEvents = Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0, object: window) })
            .sink { [weak self, weak window] event in
                guard let self, let window, window === nsWindow, !isClosing,
                      !window.isMiniaturized, window.tabGroup?.selectedWindow.map({ $0 === window }) ?? true else { return }
                if event.name != NSWindow.didDeminiaturizeNotification {
                    guard sceneReady, window.isVisible, window.isKeyWindow else { return }
                }
                revealed = true
                sceneInteracted = true
                if let readyState { present(readyState) }
                else if sceneReady {
                    Task { @MainActor [weak self] in _ = await self?.wake(reveal: true) }
                }
            }
    }

    private func present(_ state: WindowState) {
        guard presented == nil, !isClosing, windowStatesManager?.isTerminating == false else { return }
        nativeEvents = nil
        presented = state
    }

    #if DEBUG
        func test_setPresented(_ state: WindowState?) {
            presented = state
        }
    #endif

    private var interactive: Bool {
        revealed || demands.values.contains { $0.interactive && $0.authorized() }
    }

    func admitWakeDispatch() -> Bool {
        guard waking, !isClosing, windowStatesManager?.isTerminating == false,
              nsWindow != nil, revealed || demands.values.contains(where: { $0.authorized() })
        else {
            if waking { withdrawIfIdle() }
            return false
        }
        return true
    }

    /// A waiter can withdraw its own request without discarding someone else's reveal.
    func wake(reveal: Bool, interactive: Bool = true, timeout: Duration? = nil, authorized: @escaping @MainActor () -> Bool = { true }) async -> WindowState? {
        guard let manager = windowStatesManager, !manager.isTerminating, !isClosing,
              !Task.isCancelled, authorized(), nsWindow != nil else { return nil }
        if let readyState {
            if reveal { present(readyState) }
            return readyState
        }
        let budget = timeout ?? manager.restoreCoordinator.wakeTimeout
        guard isDormant, budget > .zero else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                let expiry = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: budget) } catch { return }
                    self?.withdraw(id, expired: true)
                }
                demands[id] = Demand(reveal: reveal, interactive: interactive, authorized: authorized, reply: reply, expiry: expiry)
                if waking {
                    manager.restoreCoordinator.updateWake(windowID: windowID, interactive: self.interactive)
                    return
                }
                waking = true
                guard manager.restoreCoordinator.beginWake(windowID: windowID, interactive: self.interactive) else {
                    waking = false
                    finish(nil)
                    return
                }
                factory = Task(priority: interactive ? .userInitiated : .utility) { @MainActor [weak self] in
                    if !interactive { await Task.yield() }
                    // A replacement must not reuse the route ID while the old state is retiring.
                    await self?.discardedStateTeardown?.value
                    guard !Task.isCancelled, let self, admitWakeDispatch(), let entry = savedEntry else { return }
                    discardedStateTeardown = nil
                    factory = nil
                    materialize(manager, alreadyClaimed: true)
                    guard admitWakeDispatch(), let state else { return }
                    state.applyWindowRestoreEntry(entry) { [weak self] in self?.executionChanged() }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.withdraw(id, expired: false)
            }
        }
    }

    /// Expiry withdraws only the caller. An in-flight writer retains its dispatch permit
    /// until real completion, even when the last request has left.
    private func withdraw(_ id: UUID, expired: Bool) {
        guard let demand = demands.removeValue(forKey: id) else { return }
        demand.expiry.cancel()
        demand.reply.resume(returning: nil)
        if expired, demand.reveal, revealed { wakeDelayed = true }
        withdrawIfIdle()
    }

    private func withdrawIfIdle() {
        guard waking, let manager = windowStatesManager else { return }
        if !isClosing, nsWindow != nil, revealed || demands.values.contains(where: { $0.authorized() }) {
            manager.restoreCoordinator.updateWake(windowID: windowID, interactive: interactive)
            return
        }
        finish(nil)
        guard state?.hasUnfinishedRestoreExecution != true || state?.restoreLifetime.hasPendingEntry == true else { return }
        factory?.cancel()
        factory = nil
        waking = false
        discardUnpublishedState()
        manager.restoreCoordinator.endWake(windowID: windowID, ready: false)
    }

    func executionChanged() {
        guard waking, factory == nil, !isClosing, let manager = windowStatesManager, !manager.isTerminating,
              let state, state.restoreLifetime.hasAcceptedRestore, !state.hasUnfinishedRestoreExecution,
              let entry = savedEntry else { return }
        let active = state.workspaceManager.activeWorkspaceID
        let matched = active != nil && (entry.workspaceID == nil || active == entry.workspaceID)
        let reveal = revealed || demands.values.contains { $0.reveal && $0.authorized() }
        waking = false
        if reveal || (matched && demands.values.contains(where: { $0.authorized() })) {
            publish(state, manager: manager, claimed: true, reveal: reveal)
        }
        if readyState == nil { discardUnpublishedState() }
        manager.restoreCoordinator.endWake(windowID: windowID, ready: readyState != nil)
        finish(matched ? readyState : nil)
        manager.windowRestoreExecutionDidChange()
    }

    private func discardUnpublishedState() {
        guard let state, readyState == nil, !isClosing, windowStatesManager?.isTerminating == false else { return }
        self.state = nil
        proxy?.windowState = nil
        state.windowDelegateProxy = nil
        state.attachWindow(nil)
        // Only the transient composition is leaving. The shell still owns its saved row.
        state.beginClose(preservingOversightIntent: false, discardingUnpublishedState: true)
        discardedStateTeardown = Task { await state.tearDown() }
    }

    private func finish(_ result: WindowState?) {
        let pending = demands
        demands.removeAll()
        for demand in pending.values {
            demand.expiry.cancel()
            demand.reply.resume(returning: !isClosing && demand.authorized() ? result : nil)
        }
    }

    func terminate() {
        tabAssembly = nil
        initialToolsRegistration?.cancel()
        initialToolsRegistration = nil
        nativeEvents = nil
        waking = false
        factory?.cancel()
        factory = nil
        finish(nil)
    }

    var allowsMCPTools: Bool {
        if let live = readyState { return live.mcpServer.windowToolsAreRequested }
        guard isDormant, let entry = savedEntry else { return false }
        return entry.mcpToolsEnabled ?? GlobalSettingsStore.shared.mcpAutoStart()
    }

    /// Only for policy-admitted explicit targets. Passive discovery never enters this path.
    func wakeForMCP(timeout: Duration? = nil, authorized: @escaping @MainActor () -> Bool) async -> WindowState? {
        guard allowsMCPTools, let workspaceID = savedEntry?.workspaceID,
              let state = await wake(reveal: false, timeout: timeout, authorized: { [weak self] in
                  self?.allowsMCPTools == true && authorized()
              }) else { return nil }
        let server = state.mcpServer
        await initialToolsRegistration?.value
        _ = await server.windowToolTransitionTail?.value
        guard !Task.isCancelled, authorized(), !isClosing, windowStatesManager?.isTerminating == false,
              windowStatesManager?.mcpEnabledWindow(withID: windowID) === state,
              server.windowToolsAreRequested, state.workspaceManager.activeWorkspaceID == workspaceID,
              !state.workspaceManager.isSwitchingWorkspace else { return nil }
        return state
    }
}
