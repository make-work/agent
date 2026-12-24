import AppKit
import Combine

/// Makes many changes between two display refreshes cost one window one redraw.
///
/// Stores keep their newest value at once. Only the signal that makes SwiftUI redraw waits here,
/// together with the window's pending session refresh. In a hidden window both wait until it is
/// shown. Without a window nothing waits.
@MainActor
final class AgentWindowScreenUpdates: NSObject {
    private var waitingSignals: [ObjectIdentifier: ObservableObjectPublisher] = [:]
    private var waitingRefresh: (() -> Void)?
    private weak var window: NSWindow?
    private var displayLink: CADisplayLink?
    private var isVisible = true

    var isWindowHidden: Bool {
        displayLink != nil && !isVisible
    }

    /// The display link keeps this object alive until the window is detached.
    func attach(to window: NSWindow?) {
        if let window, window === self.window { return }
        displayLink?.invalidate()
        displayLink = nil
        self.window = window
        guard let window else {
            run()
            return
        }
        let link = window.displayLink(target: self, selector: #selector(displayWillRefresh))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
        resumeIfNeeded()
    }

    func setVisible(_ visible: Bool) {
        isVisible = visible
        if visible { run() } else { displayLink?.isPaused = true }
    }

    func redraw(_ signal: ObservableObjectPublisher) {
        guard displayLink != nil else {
            signal.send()
            return
        }
        waitingSignals[ObjectIdentifier(signal)] = signal
        resumeIfNeeded()
    }

    /// Replaces a refresh that is already waiting, so callers keep their own record of what is due.
    func requestRefresh(_ refresh: @escaping () -> Void) {
        guard displayLink != nil else {
            refresh()
            return
        }
        waitingRefresh = refresh
        resumeIfNeeded()
    }

    /// Refreshes first, so the stores it changes are redrawn in the same pass.
    func run() {
        let refresh = waitingRefresh
        waitingRefresh = nil
        refresh?()
        let signals = waitingSignals.values
        waitingSignals = [:]
        for signal in signals {
            signal.send()
        }
        displayLink?.isPaused = true
        resumeIfNeeded()
    }

    private func resumeIfNeeded() {
        guard isVisible, waitingRefresh != nil || !waitingSignals.isEmpty else { return }
        displayLink?.isPaused = false
    }

    @objc private func displayWillRefresh(_: CADisplayLink) {
        run()
    }
}
