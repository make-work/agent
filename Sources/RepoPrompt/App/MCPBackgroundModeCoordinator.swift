import AppKit
import RepoPromptShared

@MainActor
final class MCPBackgroundModeCoordinator: NSObject {
    static let shared = MCPBackgroundModeCoordinator()

    private var statusItem: NSStatusItem?
    private(set) var backgroundedWindowID: Int?

    var isBackgrounded: Bool {
        backgroundedWindowID != nil
    }

    func background(windowState: WindowState) {
        guard let window = windowState.nsWindow else { return }
        backgroundedWindowID = windowState.windowID
        installStatusItemIfNeeded()
        updateStatusMenu(with: windowState)
        // Hide the window without tearing down its SwiftUI scene.
        window.orderOut(nil)
    }

    func restore() {
        restore(activate: true)
    }

    /// - Parameter activate: Pass `false` when the user did not ask for the window, so it appears
    ///   without taking the keyboard from what they are typing in.
    func restore(activate: Bool) {
        let windowID = backgroundedWindowID
        backgroundedWindowID = nil
        removeStatusItem()

        guard let windowID else { return }
        let state = WindowStatesManager.shared.window(withID: windowID)
        if let window = state?.nsWindow {
            Self.present(window, activate: activate)
        }
    }

    static func present(
        _ window: NSWindow,
        activate: Bool,
        activateApp: @MainActor () -> Void = { NSApplication.shared.activate(ignoringOtherApps: true) }
    ) {
        if activate {
            activateApp()
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            NSApp?.unhideWithoutActivation()
            if window.isMiniaturized { window.deminiaturize(nil) } else { window.orderFront(nil) }
        }
    }

    func clearIfBackgroundedWindow(windowID: Int) {
        guard backgroundedWindowID == windowID else { return }
        backgroundedWindowID = nil
        removeStatusItem()
    }

    func resetForTermination() {
        backgroundedWindowID = nil
        removeStatusItem()
    }

    func showConnectionsDashboard() {
        if let target = preferredWindow { showConnectionsDashboard(in: target) }
    }

    func showSetupGuide() {
        showSetupGuide { SettingsWindowCoordinator.shared.open(windowState: $0, selectedTab: $1) }
    }

    func showSetupGuide(openSettings: (WindowState, SettingsTab) -> Void) {
        guard let target = preferredWindow, canShow(target) else { return }
        if AgentOnboardingGate.usesAgentSetup {
            openSettings(target, .setupWizard)
            return
        }
        target.wantsSetupGuide = true
        show(target)
        NotificationCenter.default.post(name: .showAgentOnboardingWizard, object: nil, userInfo: ["windowID": target.windowID])
    }

    private var preferredWindow: WindowState? {
        let windows = WindowStatesManager.shared.allWindows.filter { !$0.isClosing && $0.nsWindow != nil }
        let keyWindow = NSApplication.shared.keyWindow
        return windows.first { $0.nsWindow === (keyWindow?.sheetParent ?? keyWindow) }
            ?? windows.last { $0.nsWindow?.isVisible == true }
            ?? windows.last
    }

    func showConnectionsDashboard(windowID: Int) {
        guard let target = WindowStatesManager.shared.window(withID: windowID) else { return }
        showConnectionsDashboard(in: target)
    }

    private func showConnectionsDashboard(in target: WindowState) {
        guard canShow(target) else { return }
        target.wantsMCPStatusSheet = true
        show(target)
        NotificationCenter.default.post(name: .showMCPStatusWindow, object: nil, userInfo: ["windowID": target.windowID])
    }

    private func canShow(_ target: WindowState) -> Bool {
        !WindowStatesManager.shared.isTerminating && NSApplication.shared.modalWindow == nil
            && !target.isClosing && target.nsWindow.map { $0.attachedSheet == nil } == true
    }

    private func show(_ target: WindowState) {
        if backgroundedWindowID == target.windowID {
            restore()
        } else {
            if target.nsWindow?.isMiniaturized == true { target.nsWindow?.deminiaturize(nil) }
            target.focusWindowIfPossible()
        }
    }

    @objc private func showConnectionsDashboardAction(_ sender: Any?) {
        guard let backgroundedWindowID else { return }
        showConnectionsDashboard(windowID: backgroundedWindowID)
    }

    @objc private func restoreAction(_ sender: Any?) {
        // Only “Show RepoPrompt” is explicit user intent. Deep links also call restore().
        let id = backgroundedWindowID
        restore()
        if let id { WindowStatesManager.shared.indexedRegisteredWindow(withID: id)?.operatorPresenceFocusGained(userInitiated: true) }
    }

    @objc private func quitAction(_ sender: Any?) {
        NSApplication.shared.terminate(nil)
    }

    private func installStatusItemIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = smallAppIconImage()
            button.imagePosition = .imageOnly
            button.title = ""
        }
        statusItem = item
    }

    private func smallAppIconImage() -> NSImage? {
        let size = NSSize(width: 20, height: 20)
        switch MCPFilesystemIdentity.current.product {
        case .repoPromptCE: break
        case .minibrainAgent:
            // Both products can sit in the menu bar, so this one must not show the shared logo.
            if let glyph = NSImage(systemSymbolName: "brain", accessibilityDescription: MCPFilesystemIdentity.current.menuDisplayName) {
                glyph.isTemplate = true
                return glyph
            }
        }
        if let image = NSImage(named: "RepoPromptLogoNoBg_Monochrome") {
            image.size = size
            image.isTemplate = false
            return image
        }
        guard let base = NSApp.applicationIconImage else { return nil }
        let image = (base.copy() as? NSImage) ?? base
        image.size = size
        return image
    }

    private func updateStatusMenu(with windowState: WindowState) {
        guard let item = statusItem else { return }
        let menu = NSMenu()
        let workspaceTitle = "MCP Active: \(windowState.workspaceDisplayName)"
        let workspaceItem = NSMenuItem(title: workspaceTitle, action: nil, keyEquivalent: "")
        workspaceItem.isEnabled = false
        menu.addItem(workspaceItem)
        menu.addItem(.separator())
        let showItem = NSMenuItem(title: "Show \(MCPFilesystemIdentity.current.menuDisplayName)", action: #selector(restoreAction(_:)), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        let connectionsItem = NSMenuItem(title: "Show MCP Connections…", action: #selector(showConnectionsDashboardAction(_:)), keyEquivalent: "")
        connectionsItem.target = self
        menu.addItem(connectionsItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit \(MCPFilesystemIdentity.current.menuDisplayName)", action: #selector(quitAction(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
    }

    private func removeStatusItem() {
        guard let item = statusItem else { return }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }
}
