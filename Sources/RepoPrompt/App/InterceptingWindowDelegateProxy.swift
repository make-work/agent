import AppKit

@MainActor
final class InterceptingWindowDelegateProxy: NSObject, NSWindowDelegate {
    weak var host: MainWindowSceneHost?

    convenience init(host: MainWindowSceneHost, forwardedDelegate: NSWindowDelegate?) {
        self.init(windowState: nil, forwardedDelegate: forwardedDelegate)
        self.host = host
    }

    weak var windowState: WindowState?
    weak var forwardedDelegate: NSWindowDelegate?

    init(windowState: WindowState?, forwardedDelegate: NSWindowDelegate?) {
        self.windowState = windowState
        self.forwardedDelegate = forwardedDelegate
        super.init()
    }

    func window(_ window: NSWindow, didDecodeRestorableState state: NSCoder) {
        if let host, window.delegate === self {
            host.decodedWindow = window
            host.sceneSample?.decoded = true
        } else if windowState?.windowDelegateProxy === self, window.delegate === self {
            windowState?.sceneSample?.decoded = true
        }
        forwardedDelegate?.window?(window, didDecodeRestorableState: state)
    }

    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        (host?.sceneSample ?? windowState?.sceneSample)?.encoded = true
        forwardedDelegate?.window?(window, willEncodeRestorableState: state)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let windowState else {
            guard let host else { return forwardedDelegate?.windowShouldClose?(sender) ?? true }
            return host.shouldClose(sender) { forwardedDelegate?.windowShouldClose?(sender) ?? true }
        }
        switch windowState.closeCoordinator.handleCloseAttempt(for: sender) {
        case .allow:
            // Set isClosing early to suppress @Published mutations before AppKit
            // sends focus/key events during close (fixes EXC_BAD_ACCESS in ObservationTracking).
            let shouldClose = forwardedDelegate?.windowShouldClose?(sender) ?? true
            if shouldClose {
                windowState.beginClose()
            }
            return shouldClose
        case .background, .confirm, .denyDuplicatePrompt:
            return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let current = host?.nsWindow ?? windowState?.nsWindow,
           let closing = notification.object as? NSWindow, closing !== current { return }
        host?.terminate()
        windowState?.closeCoordinator.windowWillClose()
        // Backstop: ensure beginClose is called even if windowShouldClose was bypassed.
        windowState?.beginClose()

        if let windowID = windowState?.windowID {
            MCPBackgroundModeCoordinator.shared.clearIfBackgroundedWindow(windowID: windowID)
        }
        if let windowState { WindowContentView.close(windowState) } else { host?.closeShell() }
        forwardedDelegate?.windowWillClose?(notification)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        if let windowID = windowState?.windowID {
            MCPBackgroundModeCoordinator.shared.clearIfBackgroundedWindow(windowID: windowID)
        }
        forwardedDelegate?.windowDidBecomeKey?(notification)
    }

    @objc(windowDidOrderOffScreen:)
    func windowDidOrderOffScreen(_ notification: Notification) {
        // AppKit can cache this selector after SwiftUI releases its delegate.
        guard let forwardedDelegate else {
            return
        }

        let selector = #selector(InterceptingWindowDelegateProxy.windowDidOrderOffScreen(_:))
        guard forwardedDelegate.responds(to: selector) else {
            return
        }
        _ = forwardedDelegate.perform(selector, with: notification)
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        return forwardedDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwardedDelegate
    }
}
