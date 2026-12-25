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
    /// Set once the contents are drawn. A window that starts minimized has only `readyState` until it is first shown.
    @Published private(set) var presented: WindowState?
    private var contentRequested = false
    private var firstShowEvents: AnyCancellable?
    var awaitsFirstShow: Bool {
        firstShowEvents != nil
    }

    @Published private(set) var title = WindowTitleFormatter.defaultTitle
    private var titleObservation: AnyCancellable?
    private var proxy: InterceptingWindowDelegateProxy?
    weak var nsWindow: NSWindow?
    var pendingRestorePlacement: WindowRestorePlacementPlanner.Placement?
    var restoredTabOrderIndex: Int?
    private var closing = false {
        didSet { windowStatesManager?.publishRoutingInventory() }
    }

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
        didSet {
            if sceneInteracted, awaitsFirstShow { requestContent() }
        }
    }

    private(set) var readyState: WindowState?
    private var initialToolsRegistration: Task<Void, Never>?
    private var tabAssembly: AnyCancellable?
    private(set) var awaitingNativeTabs = false
    private var placementTrace: AnyCancellable?
    private var settlementTrace: AnyCancellable?
    private var transcriptTrace: AnyCancellable?
    #if DEBUG
        private(set) var materializationCount = 0
        var automaticProviderModelDiscoveryEnabledForTesting = true
        var claudeControllerFactoryForTesting: ClaudeAgentModeCoordinator.ClaudeControllerFactory?
    #endif

    init(sceneSample: WindowRestoreCoordinator.SceneSample, windowStatesManager: WindowStatesManager? = nil) {
        windowID = WindowState.allocateWindowID()
        self.sceneSample = sceneSample
        self.windowStatesManager = windowStatesManager ?? .shared
        sceneID = UUID()
    }

    init(state: WindowState) {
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
        if awaitsFirstShow, attachmentChanged || window?.delegate !== proxy {
            requestContent()
            if attachmentChanged { firstShowEvents = nil }
        }
        tabAssembly = nil
        nsWindow = window
        if window == nil { proxy?.install(on: nil) }
        if let window {
            if awaitingNativeTabs { observeTabAssembly() }
            observeSceneMove(window)
            installProxy(window)
            configureWindowChrome(for: window)
        }
        state?.attachWindow(window)
        if attachmentChanged, let window, nsWindow === window, let readyState, StartupPhaseLog.tracesWindowLifecycle {
            observePlacement(readyState, at: .reattach)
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

    func materialize(_ manager: WindowStatesManager, verifiedLaunch: Bool = false) {
        guard state == nil, !isClosing, !manager.isTerminating else { return }
        #if DEBUG
            let automaticDiscovery = automaticProviderModelDiscoveryEnabledForTesting
            let claudeFactory = claudeControllerFactoryForTesting
        #else
            let automaticDiscovery = true
            let claudeFactory: ClaudeAgentModeCoordinator.ClaudeControllerFactory? = nil
        #endif
        let state = WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            automaticProviderModelDiscoveryEnabled: automaticDiscovery,
            openRequestID: sceneID,
            sceneHost: self,
            visibleClaudeControllerFactory: claudeFactory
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
        publish(state, manager: manager, verifiedLaunch: verifiedLaunch)
    }

    private func publish(_ state: WindowState, manager: WindowStatesManager, verifiedLaunch: Bool) {
        guard readyState == nil, !isClosing, !manager.isTerminating else { return }
        readyState = state
        manager.registerWindowState(state, host: self, verifiedLaunch: verifiedLaunch)
        sceneID = state.sceneID
        guard !isClosing, !manager.isTerminating else { return }
        waitForFirstShowIfMinimized(state)
        tracePresentation(state)
        logPresentation(state)
        if !awaitsFirstShow { present(state) }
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
        materialize(manager, verifiedLaunch: decision == .launch)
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

    func restoreNativeTabs(_ entry: WindowSessionEntry, placement: WindowRestorePlacementPlanner.Placement) {
        placementOwner.restoredTabOrderIndex = placement.tabOrderIndex
        if entry.tabGroup != nil {
            requestContent()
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

    // MARK: - First show only. Contents stay in place when a drawn window hides or minimizes again.

    private func canWaitForFirstShow(_ state: WindowState, in window: NSWindow) -> Bool {
        guard !contentRequested, presented == nil, !isClosing, windowStatesManager?.isTerminating == false,
              nsWindow === window, state.nsWindow === window, let proxy, window.delegate === proxy,
              !sceneInteracted, !awaitingNativeTabs, savedEntry?.tabGroup == nil,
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

    private func waitForFirstShowIfMinimized(_ state: WindowState) {
        guard let window = nsWindow, canWaitForFirstShow(state, in: window) else { return }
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
        // Explicit activation is transient. Ask for the first build now;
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
        // A tool's workspace switch waits for this answer, so the window has to come up to ask for it.
        let question = state.workspaceManager.$pendingSwitchConfirmation
            .receive(on: DispatchQueue.main)
            .filter { [weak state] _ in
                guard let state, !state.isClosing else { return false }
                return state.workspaceManager.pendingSwitchConfirmation != nil
            }
            .handleEvents(receiveOutput: { [weak window] _ in
                if let window { MCPBackgroundModeCoordinator.present(window, activate: false) }
            })
            .map { _ in () }
        firstShowEvents = events.merge(with: activation, visible, ownershipChanged, membership, question)
            .sink { [weak self, weak window] _ in
                guard let self, let window, window === nsWindow else { return }
                requestContent()
            }
        if canWaitForFirstShow(state, in: window) {
            state.agentModeViewModel.loadOpenChatBeforeFirstShow()
        } else {
            firstShowEvents = nil
        }
    }

    func requestContent() {
        guard !isClosing, windowStatesManager?.isTerminating == false else { return }
        contentRequested = true
        guard awaitsFirstShow, let readyState else { return }
        let requestedAt = DispatchTime.now()
        firstShowEvents = nil
        WorkspaceRevealTrace.record(.contentRequested, window: windowID, fields: [:], at: requestedAt)
        logPresentation(readyState)
        present(readyState)
    }

    private func present(_ state: WindowState) {
        guard presented == nil, !isClosing, windowStatesManager?.isTerminating == false else { return }
        presented = state
    }

    func terminate() {
        contentRequested = true
        firstShowEvents = nil
        placementTrace = nil
        settlementTrace = nil
        transcriptTrace = nil
        tabAssembly = nil
        initialToolsRegistration?.cancel()
        initialToolsRegistration = nil
    }

    // MARK: - Passive lifecycle observations

    /// Also in normal launches: whether AppKit already reports a minimized window as such when it attaches.
    private func logPresentation(_ state: WindowState) {
        StartupPhaseLog.mark(.windowPresentation, window: windowID, fields: placementFields(state))
    }

    private func placementFields(_ state: WindowState) -> [String: Int] {
        var fields = WorkspaceRevealTrace.nativeFields(state)
        fields["deferred"] = awaitsFirstShow ? 1 : 0
        fields["assembling"] = awaitingNativeTabs ? 1 : 0
        fields["decoded"] = nsWindow != nil && decodedWindow === nsWindow ? 1 : 0
        return fields
    }

    private func tracePresentation(_ state: WindowState) {
        guard StartupPhaseLog.tracesWindowLifecycle else { return }
        observePlacement(state, at: .present)
        settlementTrace = NotificationCenter.default.publisher(for: StartupPhaseLog.restoreSettled)
            .sink { [weak self] _ in
                guard let self, !isClosing, let readyState,
                      case .settled = windowStatesManager?.restoreCoordinator.phase else { return }
                samplePlacement(readyState, at: .settled)
                settlementTrace = nil
            }
        // Observe the existing publication even before the contents exist. Never load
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
                guard let self, let window, window === nsWindow, !isClosing, let readyState,
                      windowStatesManager?.isTerminating == false, let point = signals[note.name] else { return }
                samplePlacement(readyState, at: point)
                if point == .deminiaturized { WorkspaceRevealTrace.armInput() }
            }
    }

    private func samplePlacement(_ state: WindowState, at point: WorkspaceRevealTrace.Milestone) {
        WorkspaceRevealTrace.record(point, window: windowID, fields: placementFields(state))
    }
}
