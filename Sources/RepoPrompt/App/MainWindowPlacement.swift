import AppKit

@MainActor
protocol MainWindowPlacement: AnyObject {
    var windowID: Int { get }
    var nsWindow: NSWindow? { get }
    var isClosing: Bool { get }
    var openIntent: MainWindowOpenIntent? { get }
    var windowStatesManager: WindowStatesManager? { get }
    var pendingRestorePlacement: WindowRestorePlacementPlanner.Placement? { get set }
    var restoredTabOrderIndex: Int? { get set }
}

extension WindowState: MainWindowPlacement {}

extension MainWindowSceneHost: MainWindowPlacement {
    var placementOwner: any MainWindowPlacement {
        if let state { return state }
        return self
    }
}

extension MainWindowPlacement {
    func configureWindowChrome(for window: NSWindow) {
        window.isRestorable = (windowStatesManager ?? .shared).usesNativeWindowRestoration
        // Give independently created SwiftUI scenes one explicit main-window tabbing group so
        // AppKit keeps Merge All Windows available from whichever main window is active.
        window.tabbingIdentifier = WindowState.mainWindowTabbingIdentifier
        window.tabbingMode = .automatic

        // Keep titlebar visually continuous with content (no horizontal separator).
        window.toolbar?.showsBaselineSeparator = false
        if #unavailable(macOS 15.0) {
            window.titleVisibility = .hidden
        }
        // SwiftUI can recreate toolbar chrome during toolbar updates; re-apply on next runloop.
        DispatchQueue.main.async { [weak window] in
            window?.toolbar?.showsBaselineSeparator = false
            if #unavailable(macOS 15.0) {
                window?.titleVisibility = .hidden
            }
        }
    }

    private var sessionWindow: NSWindow? {
        nsWindow?.tabGroup?.selectedWindow ?? nsWindow
    }

    var frameDescriptor: String? {
        if let frame = pendingRestorePlacement?.frame { return NSStringFromRect(frame) }
        return sessionWindow.map { NSStringFromRect($0.frame) }
    }

    var sessionMiniaturized: Bool? {
        pendingRestorePlacement?.isMiniaturized ?? sessionWindow?.isMiniaturized
    }

    var tabGroupPosition: (group: ObjectIdentifier, index: Int, selected: Bool)? {
        guard let window = nsWindow,
              let group = window.tabGroup,
              group.windows.count > 1,
              let index = group.windows.firstIndex(of: window)
        else { return nil }
        return (ObjectIdentifier(group), index, group.selectedWindow === window)
    }

    func applyRestorePlacement(_ placement: WindowRestorePlacementPlanner.Placement) {
        restoredTabOrderIndex = placement.tabOrderIndex
        pendingRestorePlacement = placement
        applyPendingRestorePlacementIfPossible()
    }

    func applyPendingRestorePlacementIfPossible() {
        guard !isClosing, let placement = pendingRestorePlacement, let window = nsWindow else { return }
        let manager = windowStatesManager ?? WindowStatesManager.shared
        if let hostID = placement.tabHostWindowID {
            if let hostState = manager.sceneHosts.first(where: { $0.windowID == hostID })?.placementOwner, !hostState.isClosing {
                guard let hostWindow = hostState.nsWindow else {
                    // Host is registered but its NSWindow has not attached yet; wait for reconcile.
                    return
                }
                if hostWindow !== window, let group = hostWindow.tabGroup {
                    pendingRestorePlacement = nil
                    let selected = group.selectedWindow.flatMap { $0 === window ? nil : $0 } ?? hostWindow
                    let siblings = group.windows.filter { $0 !== window }
                    let index = siblings.firstIndex { tab in
                        guard let order = manager.sceneHosts.first(where: { $0.placementOwner.nsWindow === tab })?.placementOwner.restoredTabOrderIndex,
                              let childOrder = restoredTabOrderIndex else { return false }
                        return order > childOrder
                    } ?? siblings.count
                    if group.windows.firstIndex(of: window) != index {
                        if group.windows.contains(window) { group.removeWindow(window) }
                        hostWindow.tabGroup?.insertWindow(window, at: index)
                    }
                    guard let group = hostWindow.tabGroup else { return }
                    if case .restore = openIntent, group.selectedWindow !== selected, group.windows.contains(selected) {
                        group.selectedWindow = selected
                    }
                    return
                }
            }
            // A closed host leaves this window with its own saved placement.
        }
        // A typed recovery scene can already be visible or automatically tabbed
        // by the time SwiftUI hands us its window. Isolate it before moving or
        // minimizing it so an unrelated frontmost group never goes to the Dock.
        let mode = window.tabbingMode
        defer { window.tabbingMode = mode }
        if case .restore = openIntent {
            window.tabbingMode = .disallowed
            if let group = window.tabGroup, group.windows.count > 1 {
                group.removeWindow(window)
            }
        }
        if let frame = placement.frame {
            window.setFrame(frame, display: window.isVisible)
        }
        pendingRestorePlacement = nil
        let app = NSApplication.shared
        let canPresent = app.isActive && app.keyWindow == nil && app.mainWindow == nil && manager.attachedSceneCount == 1
        let presentation = placement.presentation(for: openIntent, canPresentInitialWindow: canPresent)
        switch presentation {
        case .unchanged: break
        case .initial: window.makeKeyAndOrderFront(nil)
        case .background, .miniaturized:
            if !window.isMiniaturized { window.orderBack(nil) }
            if presentation == .miniaturized, !window.isMiniaturized { window.miniaturize(nil) }
        }
    }
}
