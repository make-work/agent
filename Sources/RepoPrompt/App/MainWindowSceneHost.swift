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

    init(sceneSample: WindowRestoreCoordinator.SceneSample, windowStatesManager: WindowStatesManager = .shared) {
        windowID = WindowState.allocateWindowID()
        self.sceneSample = sceneSample
        self.windowStatesManager = windowStatesManager
        sceneID = UUID()
    }

    init(state: WindowState) {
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
        if let proxy, window.delegate !== proxy {
            proxy.forwardedDelegate = window.delegate
            window.delegate = proxy
        }
    }

    func attachWindow(_ window: NSWindow?) {
        guard window == nil || !isClosing else { return }
        nsWindow = window
        if let window {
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
        sceneBinding = nil
        guard let manager = windowStatesManager, !manager.isTerminating else { return }
        manager.unregisterHost(self)
    }

    private func materialize(_ manager: WindowStatesManager) {
        guard state == nil, !isClosing, !manager.isTerminating else { return }
        let state = WindowState(
            domainRuntime: AppDomainRuntimeComposition.shared.runtime,
            openRequestID: sceneID,
            sceneHost: self
        )
        self.state = state
        proxy?.windowState = state
        state.windowDelegateProxy = proxy
        state.attachWindow(nsWindow)
        manager.registerWindowState(state, host: self)
        sceneID = state.sceneID
        guard !isClosing, !manager.isTerminating else { return }
        // Never unmount the Agent route on hide, tab switches or re-minimization.
        presented = state
        titleObservation = state.$displayedWindowTitle.removeDuplicates().sink { [weak self] in self?.title = $0 }
        #if DEBUG
            if AppLaunchConfiguration.current.forcesMCPAutoStart, state.restoreLifetime.protectedEntry?.mcpToolsEnabled != false {
                state.setupMCPAutoStart()
            }
        #endif
        if state.restoreLifetime.protectedEntry?.mcpToolsEnabled == nil, GlobalSettingsStore.shared.mcpAutoStart() {
            Task { [weak self] in
                guard let self, !isClosing, !manager.isTerminating else { return }
                _ = await state.mcpServer.setWindowToolsEnabled(true, publishesRequestChange: false)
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
        materialize(manager)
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
}
