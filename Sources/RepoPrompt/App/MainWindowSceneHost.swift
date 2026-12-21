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
    @Published private(set) var isAgentDetailDeferred = false
    private let defersMinimizedAgentDetail: Bool
    private var detailRequested = false
    private var detailEvents: AnyCancellable?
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
    var sceneInteracted = false {
        didSet { if sceneInteracted, isAgentDetailDeferred { requestAgentDetail() } }
    }

    let allowsDormancy: Bool
    private(set) var readyState: WindowState?
    private var initialToolsRegistration: Task<Void, Never>?
    private var tabAssembly: AnyCancellable?
    private(set) var awaitingNativeTabs = false
    private var nativeEvents: AnyCancellable?
    private var placementTrace: AnyCancellable?
    private var settlementTrace: AnyCancellable?
    private var transcriptTrace: AnyCancellable?
    private var revealed = false
    private var waking = false
    private var factory: Task<Void, Never>?
    private(set) var discardedStateTeardown: Task<Void, Never>?
    #if DEBUG
        private(set) var materializationCount = 0
        var automaticProviderModelDiscoveryEnabledForTesting = true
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

    init(
        sceneSample: WindowRestoreCoordinator.SceneSample, windowStatesManager: WindowStatesManager? = nil,
        allowsDormancy: Bool = false, defersMinimizedAgentDetail: Bool = false
    ) {
        self.allowsDormancy = allowsDormancy
        self.defersMinimizedAgentDetail = defersMinimizedAgentDetail
        windowID = WindowState.allocateWindowID()
        self.sceneSample = sceneSample
        self.windowStatesManager = windowStatesManager ?? .shared
        sceneID = UUID()
    }

    init(state: WindowState) {
        defersMinimizedAgentDetail = false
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
        tracePresentation(state)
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
        let attachmentChanged = window == nil || window !== nsWindow
        if attachmentChanged { placementTrace = nil }
        if isAgentDetailDeferred, attachmentChanged || window?.delegate !== proxy {
            requestAgentDetail()
            if attachmentChanged { detailEvents = nil }
        }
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
        if attachmentChanged, let window, nsWindow === window, let presented, StartupPhaseLog.tracesWindowLifecycle {
            observePlacement(presented, at: .reattach)
        }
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

    func materialize(_ manager: WindowStatesManager, alreadyClaimed: Bool = false, verifiedLaunch: Bool = false) {
        guard state == nil, !isClosing, !manager.isTerminating else { return }
        #if DEBUG
            let automaticDiscovery = automaticProviderModelDiscoveryEnabledForTesting
        #else
            let automaticDiscovery = true
        #endif
        let state = WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            automaticProviderModelDiscoveryEnabled: automaticDiscovery,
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
            publish(state, manager: manager, claimed: alreadyClaimed, reveal: true, verifiedLaunch: verifiedLaunch)
        }
    }

    private func publish(
        _ state: WindowState,
        manager: WindowStatesManager,
        claimed: Bool,
        reveal: Bool,
        verifiedLaunch: Bool = false
    ) {
        guard readyState == nil, !isClosing, !manager.isTerminating else { return }
        readyState = state
        manager.registerWindowState(state, host: self, alreadyClaimed: claimed, verifiedLaunch: verifiedLaunch)
        sceneID = state.sceneID
        guard !isClosing, !manager.isTerminating else { return }
        // Never unmount the Agent route on hide, tab switches or re-minimization.
        if reveal {
            if defersMinimizedAgentDetail { deferInitialAgentDetailIfEligible(state) }
            present(state)
        }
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
        let decoded = decodedWindow === window
        // An anonymous launch candidate needs either a witnessed decode on this NSWindow
        // or the sole undecoded native-launch fallback while this host's proxy owns it.
        let decision: WindowRestoreCoordinator.SceneDecision = if adopt {
            .ordinary
        } else if sample.conflicts(with: key) {
            .blocked
        } else {
            coordinator.sceneDecision(windowID: windowID, key: key, decoded: decoded, issued: issued)
        }
        let undecodedNativeLaunch = decision == .launch && !decoded && coordinator.nativeLaunch
        let proxyInstalled = proxy != nil && window.delegate === proxy
        if decision == .launch || decision == .retire,
           sceneInteracted || window.attachedSheet != nil || (undecodedNativeLaunch && !proxyInstalled)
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
        let intent: MainWindowOpenIntent?
        let resolvedIssued: MainWindowOpenIntent?
        if adopt {
            intent = .empty
            resolvedIssued = nil
        } else if decision == .launch {
            intent = nil
            resolvedIssued = nil
        } else {
            let claimed = opener.claimPendingIntent(for: key)
            intent = claimed ?? .empty
            resolvedIssued = issued != nil ? claimed : nil
        }
        coordinator.willSynchronize(windowID)
        coordinator.resolveScene(windowID, issued: resolvedIssued)
        if !adopt, let key { sceneID = key }
        openIntent = intent
        sceneBinding = nil
        sceneReady = true
        let claimFirst: Bool = switch intent {
        case .nativeRestored, .restore: allowsDormancy
        default: false
        }
        if !claimFirst || !coordinator.windowRegistered(windowID: windowID, intent: intent, sceneID: sceneID) {
            materialize(manager, verifiedLaunch: decision == .launch)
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
        if entry.tabGroup != nil {
            requestAgentDetail()
            observeTabAssembly()
        }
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

    // MARK: - First Agent detail only. Never defer an already presented scene.

    private func canDeferDetail(_ state: WindowState, in window: NSWindow) -> Bool {
        guard !allowsDormancy, !detailRequested, presented == nil, !isClosing, windowStatesManager?.isTerminating == false,
              nsWindow === window, state.nsWindow === window, let proxy, window.delegate === proxy,
              !sceneInteracted, !revealed, !awaitingNativeTabs, savedEntry?.tabGroup == nil,
              pendingRestorePlacement == nil, state.pendingRestorePlacement == nil,
              window.isMiniaturized, !window.isKeyWindow, !window.isMainWindow, !window.isVisible,
              !window.occlusionState.contains(.visible), window.attachedSheet == nil else { return false }
        // A recovery slot may still apply placement after registration. Programmatic
        // requests may already have a foreground waiter.
        switch state.openIntent {
        case .restore, .mcp, .expiredProgrammatic: return false
        default: break
        }
        if let tabs = window.tabbedWindows, tabs.count != 1 || tabs.first !== window { return false }
        guard let group = window.tabGroup else { return true }
        return group.windows.count == 1 && group.windows.first === window
            && group.selectedWindow === window && !group.isOverviewVisible
    }

    private func deferInitialAgentDetailIfEligible(_ state: WindowState) {
        guard let window = nsWindow, canDeferDetail(state, in: window) else { return }
        let center = NotificationCenter.default
        let native = [
            NSWindow.didDeminiaturizeNotification, NSWindow.didBecomeMainNotification,
            NSWindow.didChangeOcclusionStateNotification
        ]
        let events = Publishers.MergeMany(native.map { center.publisher(for: $0, object: window) })
            .filter { [weak window] note in
                note.name != NSWindow.didChangeOcclusionStateNotification || window?.isVisible == true
                    || window?.occlusionState.contains(.visible) == true
            }
            .map { _ in () }
        // Explicit activation is transient. Ask for this tab's first build now;
        // never replay its override against a later responder. Appearance derives
        // polite question-first focus and live-bottom position from current state.
        let activation = center.publisher(for: .composerActivationRequested)
            .filter { [weak state] note in
                guard let state, note.userInfo?["windowID"] as? Int == state.windowID,
                      let tab = note.userInfo?["tabID"] as? UUID else { return false }
                return tab == state.promptManager.activeComposeTabID
            }
            .map { _ in () }
        let visible = window.publisher(for: \.isVisible, options: [.new]).filter(\.self).map { _ in () }
        let ownershipChanged = window.publisher(for: \.delegate, options: [.new])
            .filter { [weak proxy] in $0 !== proxy }.map { _ in () }
        let membership = window.publisher(for: \.tabbedWindows, options: [.new]).map { _ in () }
            .merge(with: window.publisher(for: \.tabGroup?.windows, options: [.new]).map { _ in () })
            .merge(with: window.publisher(for: \.tabGroup?.selectedWindow, options: [.new]).map { _ in () })
            .merge(with: window.publisher(for: \.tabGroup?.isOverviewVisible, options: [.new]).map { _ in () })
        detailEvents = events.merge(with: activation, visible, ownershipChanged, membership)
            .sink { [weak self, weak window] _ in
                guard let self, let window, window === nsWindow else { return }
                requestAgentDetail()
            }
        guard canDeferDetail(state, in: window) else {
            detailEvents = nil
            return
        }
        isAgentDetailDeferred = true
        if detailRequested { requestAgentDetail() }
    }

    func requestAgentDetail() {
        guard !isClosing, windowStatesManager?.isTerminating == false else { return }
        detailRequested = true
        guard isAgentDetailDeferred, detailEvents != nil else { return }
        let requestedAt = DispatchTime.now()
        detailEvents = nil
        WorkspaceRevealTrace.record(.detailRequested, window: windowID, fields: [:], at: requestedAt)
        isAgentDetailDeferred = false
    }

    private func present(_ state: WindowState) {
        guard presented == nil, !isClosing, windowStatesManager?.isTerminating == false else { return }
        nativeEvents = nil
        tracePresentation(state)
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
            if reveal {
                requestAgentDetail()
                present(readyState)
            }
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
        detailRequested = true
        detailEvents = nil
        placementTrace = nil
        settlementTrace = nil
        transcriptTrace = nil
        tabAssembly = nil
        initialToolsRegistration?.cancel()
        initialToolsRegistration = nil
        nativeEvents = nil
        waking = false
        factory?.cancel()
        factory = nil
        finish(nil)
    }

    // MARK: - Passive lifecycle observations

    private func tracePresentation(_ state: WindowState) {
        guard StartupPhaseLog.tracesWindowLifecycle else { return }
        observePlacement(state, at: .present)
        settlementTrace = NotificationCenter.default.publisher(for: StartupPhaseLog.restoreSettled)
            .sink { [weak self] _ in
                guard let self, !isClosing, let presented,
                      case .settled = windowStatesManager?.restoreCoordinator.phase else { return }
                samplePlacement(presented, at: .settled)
                settlementTrace = nil
            }
        // Observe the existing publication even before a detail exists. Never load
        // a session, flush the UI or retain rows in the deduplication key.
        transcriptTrace = state.agentModeViewModel.ui.transcript.$snapshot
            .map { WorkspaceRevealTrace.Transcript($0) }
            .removeDuplicates()
            .sink { [windowID] sample in
                WorkspaceRevealTrace.record(.transcript, window: windowID, fields: sample.fields)
            }
    }

    private func observePlacement(_ state: WindowState, at milestone: WorkspaceRevealTrace.Milestone) {
        placementTrace = nil
        guard !isClosing, windowStatesManager?.isTerminating == false else { return }
        samplePlacement(state, at: milestone)
        guard let window = nsWindow else { return }
        let signals: [Notification.Name: WorkspaceRevealTrace.Milestone] = [
            NSWindow.didMiniaturizeNotification: .miniaturized,
            NSWindow.didDeminiaturizeNotification: .deminiaturized,
            NSWindow.didBecomeKeyNotification: .becameKey
        ]
        placementTrace = Publishers.MergeMany(signals.keys.map { NotificationCenter.default.publisher(for: $0, object: window) })
            .sink { [weak self, weak window] note in
                guard let self, let window, window === nsWindow, !isClosing, let presented,
                      windowStatesManager?.isTerminating == false, let point = signals[note.name] else { return }
                samplePlacement(presented, at: point)
                if point == .deminiaturized { WorkspaceRevealTrace.armInput() }
            }
    }

    private func samplePlacement(_ state: WindowState, at point: WorkspaceRevealTrace.Milestone) {
        var fields = WorkspaceRevealTrace.nativeFields(state)
        if point == .present {
            fields["eligible"] = nsWindow.map { canDeferDetail(state, in: $0) } == true ? 1 : 0
        }
        fields["deferred"] = isAgentDetailDeferred ? 1 : 0
        fields["assembling"] = awaitingNativeTabs ? 1 : 0
        fields["decoded"] = nsWindow != nil && decodedWindow === nsWindow ? 1 : 0
        WorkspaceRevealTrace.record(point, window: windowID, fields: fields)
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
