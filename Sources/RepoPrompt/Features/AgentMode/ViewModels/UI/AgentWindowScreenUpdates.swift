import AppKit
import Combine

/// Makes many changes between two display refreshes cost one window one redraw.
///
/// Stores keep their newest value at once. Only the signal that makes SwiftUI redraw waits here,
/// together with the work that prepares what the views show. In a hidden window both wait until it
/// is shown. Without a window nothing waits.
@MainActor
final class AgentWindowScreenUpdates: NSObject {
    /// In the order they run, because refreshing the chat can change sidebar rows.
    enum Refresh: CaseIterable {
        case chat, sidebarRows
    }

    /// Sent when the window is shown or comes to the front, before it redraws, so work that waited can catch up.
    let shown = PassthroughSubject<Void, Never>()
    private var waitingSignals: [ObjectIdentifier: ObservableObjectPublisher] = [:]
    private var waitingRefreshes: [Refresh: () -> Void] = [:]
    private weak var window: NSWindow?
    private var displayLink: CADisplayLink?
    private var isVisible = true
    private var pendingAsyncRefreshCount = 0
    private var deferredShowLatest = false
    #if DEBUG
        /// Tests drive display refreshes explicitly via `run()`, avoiding wall-clock vsync races
        /// when async actor hops yield to the main run loop.
        var pausesAutomaticDisplayLinkForTesting = false
    #endif

    var hasWindow: Bool {
        displayLink != nil
    }

    var isWindowHidden: Bool {
        hasWindow && !isVisible
    }

    /// How long streamed text is collected before it is drawn. Everything that can't wait, such as
    /// approvals and the end of a turn, asks for an urgent refresh instead.
    var streamingInterval: Duration {
        window?.isMainWindow == false ? .seconds(1) : .milliseconds(125)
    }

    /// The display link keeps this object alive until the window is detached.
    func attach(to window: NSWindow?) {
        if let window, window === self.window { return }
        displayLink?.invalidate()
        displayLink = nil
        self.window = window
        guard let window else {
            deferredShowLatest = false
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
        guard visible else {
            deferredShowLatest = false
            displayLink?.isPaused = true
            return
        }
        showLatest()
    }

    /// Marks an asynchronous catch-up refresh (e.g. crossing `@AgentSessionActor`) in flight so
    /// `showLatest()` waits for it to apply before flushing queued redraw signals once.
    func beginAsyncRefresh() {
        pendingAsyncRefreshCount += 1
    }

    func endAsyncRefresh() {
        guard pendingAsyncRefreshCount > 0 else { return }
        pendingAsyncRefreshCount -= 1
        if pendingAsyncRefreshCount == 0, deferredShowLatest {
            deferredShowLatest = false
            if isVisible {
                run()
            }
        }
    }

    /// Draws everything that waits, for a window that is shown or comes to the front.
    func showLatest() {
        guard isVisible else { return }
        deferredShowLatest = true
        shown.send()
        if pendingAsyncRefreshCount == 0 {
            deferredShowLatest = false
            run()
        }
    }

    func redraw(_ signal: ObservableObjectPublisher) {
        guard hasWindow else {
            signal.send()
            return
        }
        waitingSignals[ObjectIdentifier(signal)] = signal
        resumeIfNeeded()
    }

    /// Sends a waiting redraw now, for a change that shows what the user is typing.
    func redrawNow(_ signal: ObservableObjectPublisher) {
        waitingSignals.removeValue(forKey: ObjectIdentifier(signal))?.send()
    }

    /// Replaces a waiting refresh of the same kind, so callers keep their own record of what is due.
    func request(_ kind: Refresh, _ refresh: @escaping () -> Void) {
        guard hasWindow else {
            refresh()
            return
        }
        waitingRefreshes[kind] = refresh
        resumeIfNeeded()
    }

    /// Runs a waiting refresh now, for code that reads its result.
    func finish(_ kind: Refresh) {
        waitingRefreshes.removeValue(forKey: kind)?()
    }

    /// Refreshes first, so the stores they change are redrawn in the same pass.
    func run() {
        for kind in Refresh.allCases {
            finish(kind)
        }
        let signals = waitingSignals.values
        waitingSignals = [:]
        for signal in signals {
            signal.send()
        }
        displayLink?.isPaused = true
        resumeIfNeeded()
    }

    private func resumeIfNeeded() {
        #if DEBUG
            if pausesAutomaticDisplayLinkForTesting {
                displayLink?.isPaused = true
                return
            }
        #endif
        guard isVisible, !waitingRefreshes.isEmpty || !waitingSignals.isEmpty else { return }
        displayLink?.isPaused = false
    }

    @objc private func displayWillRefresh(_: CADisplayLink) {
        run()
    }
}
