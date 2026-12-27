import AppKit
import Combine
import Observation
import SwiftUI

/// Records the first foreground window's first AppKit drawing pass, then that window's first usable
/// chat. Mount only while `current` exists. Reads the window choice in its own body, so a change
/// redraws neither the window nor the composer around it.
struct StartupDrawWitness: View {
    @Observable
    final class Startup {
        /// The first foreground window drawn. Only its chat counts.
        fileprivate(set) var windowID: Int?
    }

    /// Exists until the first usable chat or a fixed limit, whichever comes first.
    private(set) static var current: Startup? = Startup()
    private static var launchLimit: Task<Void, Never>?

    /// Covers launches that never draw a window or never reach a chat.
    static func closeAfterLaunch() {
        launchLimit = Task {
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { close() }
        }
    }

    static func close() {
        launchLimit?.cancel()
        launchLimit = nil
        guard let startup = current else { return }
        current = nil
        // The choice may still be nil. Mounted witnesses must read `current` again either way.
        startup.withMutation(keyPath: \.windowID) {}
    }

    #if DEBUG
        static func resetForTesting() {
            close()
            current = Startup()
        }
    #endif

    enum Milestone {
        case window
        case chat(tabID: UUID)
    }

    let milestone: Milestone
    let windowID: Int
    let viewModel: AgentModeViewModel

    var body: some View {
        if let startup = Self.current, startup.windowID == awaitedWindowID {
            Probe(milestone: milestone, windowID: windowID, viewModel: viewModel)
        }
    }

    private var awaitedWindowID: Int? {
        if case .chat = milestone { windowID } else { nil }
    }

    private struct Probe: NSViewRepresentable {
        let milestone: Milestone
        let windowID: Int
        let viewModel: AgentModeViewModel

        func makeNSView(context: Context) -> ProbeView {
            let view = ProbeView(milestone: milestone, windowID: windowID, viewModel: viewModel)
            view.isInputEnabled = context.environment.isEnabled
            return view
        }

        func updateNSView(_ view: ProbeView, context: Context) {
            view.milestone = milestone
            view.isInputEnabled = context.environment.isEnabled
            view.needsDisplay = true
        }

        func sizeThatFits(_: ProposedViewSize, nsView _: ProbeView, context _: Context) -> CGSize? {
            CGSize(width: 1, height: 1)
        }
    }

    class ProbeView: NSView {
        var milestone: Milestone
        var isInputEnabled = true
        private let windowID: Int
        private let viewModel: AgentModeViewModel
        private var workspaceChanges: AnyCancellable?

        init(milestone: Milestone, windowID: Int, viewModel: AgentModeViewModel) {
            self.milestone = milestone
            self.windowID = windowID
            self.viewModel = viewModel
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        func isPresented(in window: NSWindow) -> Bool {
            WindowPresentationVisibility.sample(window)
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            workspaceChanges = nil
            guard let window else { return }
            for name in WindowPresentationVisibility.windowNotifications + [
                NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification, NSWindow.didEndSheetNotification
            ] {
                NotificationCenter.default.addObserver(self, selector: #selector(drawAgain(_:)), name: name, object: window)
            }
            if case .chat = milestone {
                // Covers the active workspace, its active tab and the switch overlay. The next
                // drawing pass reads them, after the new value is stored.
                workspaceChanges = viewModel.workspaceManager?.objectWillChange.sink { [weak self] _ in self?.needsDisplay = true }
            }
            needsDisplay = true
        }

        @objc private func drawAgain(_: Notification) {
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let startup = StartupDrawWitness.current, let window, !isHiddenOrHasHiddenAncestor, isPresented(in: window) else { return }
            // Views change after this drawing pass: AppKit can drop a redraw requested inside it.
            switch milestone {
            case .window:
                guard startup.windowID == nil, window.isKeyWindow || window.isMainWindow,
                      StartupPhaseLog.once(.firstWindowDraw, window: windowID) else { return }
                Task { startup.windowID = windowID }
            case let .chat(tabID):
                guard startup.windowID == windowID, isInputEnabled, window.attachedSheet == nil, acceptsTyping(tabID),
                      StartupPhaseLog.once(.firstUsableChat, window: windowID) else { return }
                Task { StartupDrawWitness.close() }
            }
        }

        /// The composer keeps a draft once its tab is the active workspace's. The transcript and
        /// the provider may still be loading.
        private func acceptsTyping(_ tabID: UUID) -> Bool {
            guard viewModel.currentTabID == tabID, let manager = viewModel.workspaceManager,
                  !manager.isWorkspaceSwitchOverlayVisible, let workspace = manager.activeWorkspace else { return false }
            return !workspace.isSystemWorkspace && workspace.activeComposeTabID == tabID
        }
    }
}
