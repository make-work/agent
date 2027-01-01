import AppKit
import Combine
import RepoPromptDesignSystem
import SwiftUI

@MainActor
final class SettingsWindowModel: ObservableObject {
    private static let lastPageKey = "settings.lastPage"
    private let preferences: UserDefaults?
    private weak var presentation: AgentOnboardingPresentationCoordinator?

    @Published var selectedTab: SettingsTab {
        didSet {
            if selectedTab.destination == .setupWizard { openedWizard = true }
            rememberPage()
        }
    }

    /// An opened wizard stays listed until setup is finished or this window closes.
    private var openedWizard = false

    init(selectedTab: SettingsTab? = nil, preferences: UserDefaults? = nil, presentation: AgentOnboardingPresentationCoordinator? = nil) {
        self.presentation = presentation
        self.preferences = preferences
        let saved = preferences?.string(forKey: Self.lastPageKey).flatMap(SettingsTab.init(rawValue:))
        let page = selectedTab ?? saved ?? .setupWizard
        openedWizard = page.destination == .setupWizard && (presentation?.progress ?? .notStarted) == .notStarted
        self.selectedTab = page.destination == .setupWizard && !openedWizard ? .cliProviders : page
        if selectedTab != nil {
            rememberPage()
        }
    }

    /// An editor can stay open alongside first launch. Its wizard row returns to the claimant.
    func select(_ page: SettingsTab) {
        if page.destination == .setupWizard, presentation?.routeSettings(.setupWizard) == true { return }
        selectedTab = page.destination == .setupWizard && !offersWizard ? .cliProviders : page
    }

    /// First launch has no presentation here, so its own wizard is always offered.
    var offersWizard: Bool {
        guard let progress = presentation?.progress else { return true }
        return progress == .notStarted || (openedWizard && progress != .finished)
    }

    private func rememberPage() {
        guard selectedTab.section != nil else { return }
        preferences?.set(selectedTab.rawValue, forKey: Self.lastPageKey)
    }
}

/// Owns the dedicated Settings `NSWindow`, keeps its title in sync with the
/// active tab, and persists its size/position between launches.
///
/// The window is modeless, resizable, and close-only (no minimize, no zoom
/// button via `.miniaturizable`). Close semantics follow standard macOS: the
/// title-bar close button and Cmd-W dismiss the window; Escape is intentionally
/// not wired to close, so focused controls can keep using Escape as a standard
/// cancel key.
///
/// SEARCH-HELPER: Settings window, Settings NSWindow, Settings window title,
/// Settings window autosave, modeless settings, dedicated settings window.
@MainActor
final class SettingsWindowCoordinator: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = SettingsWindowCoordinator(presentation: .shared, preferences: .standard)

    private let presentation: AgentOnboardingPresentationCoordinator
    private let preferences: UserDefaults?

    /// Key used to persist the window frame between launches via
    /// `setFrameAutosaveName(_:)`.
    private static let frameAutosaveName = "RepoPrompt.SettingsWindow"

    /// Default content size used for first-open (or when no saved frame
    /// exists). Tuned so the sidebar plus a ~560pt readable detail column fit
    /// without horizontal cramping, matching the window polish in
    /// `docs/research/macos-settings-window-ux-best-practices-2026-04-18.md`.
    private static let defaultContentSize = NSSize(width: 960, height: 700)
    private static func defaultContentSize(for preset: FontScalePreset) -> NSSize {
        NSSize(
            width: preset.scaledClamped(defaultContentSize.width, max: 1180),
            height: preset.scaledClamped(defaultContentSize.height, max: 820)
        )
    }

    /// Minimum content size. Large enough that the sidebar search, section
    /// expansion, and Agent Permissions content (including the segmented
    /// scope picker) remain usable without content clipping.
    private static let minContentSize = NSSize(width: 860, height: 620)
    private static func minContentSize(for preset: FontScalePreset) -> NSSize {
        NSSize(
            width: preset.scaledClamped(minContentSize.width, max: 1040),
            height: preset.scaledClamped(minContentSize.height, max: 760)
        )
    }

    private var windowController: NSWindowController?
    private var hostingController: NSHostingController<SettingsWindowRootView>?
    private var model: SettingsWindowModel?
    private weak var targetedWindowState: WindowState?
    private var cancellables: Set<AnyCancellable> = []

    init(presentation: AgentOnboardingPresentationCoordinator, preferences: UserDefaults? = nil) {
        self.presentation = presentation
        self.preferences = preferences
        super.init()
    }

    private static let requestedPages: [Notification.Name: SettingsTab] = [
        .showAPISettingsTab: .apiGeneral,
        .showManageWorkspacesTab: .manageWorkspaces,
        .showMCPSettingsTab: .mcp,
        .showCLIProvidersTab: .cliProviders,
        .showAgentModeSettingsTab: .setupWizard,
        .showAgentsMapSettingsTab: .agentsMap,
        .showModelPresetsTab: .modelPresets,
        .showChatPresetsTab: .chatPresets,
        .showContextBuilderSettingsTab: .contextBuilder,
        .showLicenseUpdatesTab: .licenseUpdates,
        .showKeyboardShortcutsSettingsTab: .keyboardShortcuts,
        .showAgentModelsSettingsTab: .agentModels,
        .showAgentPermissionsSettingsTab: .agentPermissions,
        .showWorkspaceApprovalsSettingsTab: .permissions
    ]

    /// Answered here rather than in the project's window, whose contents may not be drawn yet.
    func observePageRequests() {
        for name in Self.requestedPages.keys {
            NotificationCenter.default.addObserver(self, selector: #selector(openRequestedPage(_:)), name: name, object: nil)
        }
    }

    static func showAgentsMap(for url: URL, in manager: WindowStatesManager) {
        let windows = manager.allWindows.filter { !$0.isClosing }
        guard let window = windows.first(where: \.isCurrentlyFocused) ?? windows.last else {
            manager.pendingURLs.append(url)
            if manager === WindowStatesManager.shared {
                AppWindowOpener.shared.requestWindowForQueuedURLs(in: manager)
            }
            return
        }
        NotificationCenter.default.post(name: .showAgentsMapSettingsTab, object: window)
    }

    @objc private func openRequestedPage(_ note: Notification) {
        guard let request = Self.pageRequest(from: note, windows: .shared) else { return }
        open(windowState: request.windowState, selectedTab: request.page)
    }

    /// The window a request names, or the focused one when it names none.
    static func pageRequest(
        from note: Notification, windows: WindowStatesManager
    ) -> (windowState: WindowState, page: SettingsTab)? {
        guard let page = requestedPages[note.name] else { return nil }
        let target = if let sender = note.object as? WindowState {
            sender
        } else if let id = note.userInfo?["windowID"] as? Int {
            windows.window(withID: id)
        } else {
            windows.allWindows.first(where: \.isCurrentlyFocused) ?? windows.latestWindowState
        }
        return target.map { ($0, page) }
    }

    /// Resolve the request before constructing a second window or touching its saved page.
    func route(windowState: WindowState, selectedTab: SettingsTab? = nil, hasAttachedSheet: Bool = false) -> SettingsWindowRootView? {
        // Global commands and the wizard belong to the claim. Never retarget another workspace's page.
        if selectedTab == nil || selectedTab?.destination == .setupWizard || presentation.setupWindowID == windowState.windowID,
           presentation.routeSettings(selectedTab) { return nil }
        if presentation.setupWindowID != nil, hasAttachedSheet { return nil }
        let model = ensureModel(selectedTab: selectedTab)
        targetedWindowState = windowState
        return SettingsWindowRootView(model: model, windowState: windowState)
    }

    func open(windowState: WindowState, selectedTab: SettingsTab? = nil) {
        guard let rootView = route(
            windowState: windowState, selectedTab: selectedTab, hasAttachedSheet: windowController?.window?.attachedSheet != nil
        ) else { return }
        let model = rootView.model

        if let hostingController, let windowController {
            hostingController.rootView = rootView
            // Directly refresh the title — the `$selectedTab` sink will also
            // fire when the tab actually changes, but an explicit retarget
            // might reuse the same tab and we still want the window chrome to
            // match the freshly targeted state.
            if let window = windowController.window {
                updateTitle(for: window, using: model.selectedTab)
            }
            show(windowController: windowController)
            return
        }

        let hostingController = Self.makeHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior.insert(.fullScreenNone)
        window.animationBehavior = .documentWindow
        window.delegate = self

        // Apply a sensible default size before attempting to restore a saved
        // frame; `setFrameAutosaveName(_:)` overwrites this when a frame has
        // been persisted for the autosave key.
        let fontPreset = FontScaleManager.shared.preset
        window.setContentSize(Self.defaultContentSize(for: fontPreset))
        window.contentMinSize = Self.minContentSize(for: fontPreset)
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)

        updateTitle(for: window, using: model.selectedTab)

        let windowController = NSWindowController(window: window)
        self.hostingController = hostingController
        self.windowController = windowController

        // Keep the window title in sync with the active tab, mirroring the
        // macOS Settings / System Settings convention where the chrome
        // reflects the current pane.
        model.$selectedTab
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak window] tab in
                guard let self, let window else { return }
                updateTitle(for: window, using: tab)
            }
            .store(in: &cancellables)

        FontScaleManager.shared.$preset
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak window] preset in
                guard let window else { return }
                Self.updateWindowSizing(window, preset: preset)
            }
            .store(in: &cancellables)

        show(windowController: windowController)
    }

    func retarget(windowState: WindowState, selectedTab: SettingsTab) {
        open(windowState: windowState, selectedTab: selectedTab)
    }

    var standaloneWizard: NSWindow? {
        model?.selectedTab.destination == .setupWizard ? windowController?.window : nil
    }

    func pickProject(for state: WindowState) async -> URL? {
        guard targetedWindowState === state, let window = standaloneWizard, window.isKeyWindow, window.attachedSheet == nil else { return nil }
        let folder = await OpenPanelService.shared.pickFolder(title: "Open Folder", attachedTo: window)
        guard targetedWindowState === state, standaloneWizard === window, !Task.isCancelled else { return nil }
        return folder
    }

    func closeStandaloneWizard() {
        guard model?.selectedTab.destination == .setupWizard, standaloneWizard?.attachedSheet == nil else { return }
        close()
    }

    func closeIfTargeting(_ windowState: WindowState) {
        guard targetedWindowState === windowState else { return }
        close()
    }

    func close() {
        windowController?.close()
        clearWindowReferences()
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === windowController?.window else { return }
        clearWindowReferences()
    }

    private func ensureModel(selectedTab: SettingsTab?) -> SettingsWindowModel {
        if let model {
            if let selectedTab {
                model.select(selectedTab)
            }
            return model
        }

        let model = SettingsWindowModel(selectedTab: selectedTab, preferences: preferences, presentation: presentation)
        self.model = model
        return model
    }

    private func show(windowController: NSWindowController) {
        if let window = windowController.window {
            Self.updateWindowSizing(window, preset: FontScaleManager.shared.preset)
        }
        NSApp.activate(ignoringOtherApps: true)
        windowController.showWindow(nil)
        windowController.window?.makeKeyAndOrderFront(nil)
    }

    static func makeHostingController<Content: View>(rootView: Content) -> NSHostingController<Content> {
        let controller = NSHostingController(rootView: rootView)
        // The window owns the viewport; a long settings pane must not replace its size constraints.
        controller.sizingOptions = []
        return controller
    }

    static func frameFittingVisibleScreen(_ frame: NSRect, visibleFrame: NSRect) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        let size = NSSize(
            width: min(frame.width, visibleFrame.width),
            height: min(frame.height, visibleFrame.height)
        )
        return NSRect(
            x: min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - size.width),
            y: min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }

    private static func updateWindowSizing(_ window: NSWindow, preset: FontScalePreset) {
        let minimum = minContentSize(for: preset)
        guard let screen = window.screen ?? NSScreen.main else {
            window.contentMinSize = minimum
            return
        }
        let availableContent = window.contentRect(forFrameRect: screen.visibleFrame).size
        window.contentMinSize = NSSize(
            width: min(minimum.width, availableContent.width),
            height: min(minimum.height, availableContent.height)
        )
        let fittedFrame = frameFittingVisibleScreen(window.frame, visibleFrame: screen.visibleFrame)
        if fittedFrame != window.frame {
            window.setFrame(fittedFrame, display: window.isVisible)
        }
    }

    private func updateTitle(for window: NSWindow, using tab: SettingsTab) {
        window.title = Self.windowTitle(for: tab)
    }

    /// Format the window title as `Settings — <Tab Title>`. Falls back to the
    /// plain "Settings" label if the tab's title is empty, which should not
    /// happen in practice but keeps the chrome sensible if it ever does.
    private static func windowTitle(for tab: SettingsTab) -> String {
        let tabTitle = tab.sidebarTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return tabTitle.isEmpty ? "Settings" : "Settings — \(tabTitle)"
    }

    private func clearWindowReferences() {
        targetedWindowState?.apiSettingsViewModel.cancelSettingsLogin()
        windowController?.window?.delegate = nil
        windowController = nil
        hostingController = nil
        model = nil
        targetedWindowState = nil
        cancellables.removeAll()
    }
}
