//
//  WindowAccessor.swift
//  RepoPrompt
//
//  Created by Eric Provencher on 2024-12-21.
//

import AppKit
import RepoPromptDesignSystem
import SwiftUI

struct WindowAccessor: NSViewRepresentable {
    var onMove: ((NSWindow?) -> Void)?
    let callback: (NSWindow?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onMove: onMove, callback: callback)
    }

    private final class AttachmentView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.schedule(window: window)
        }
    }

    func makeNSView(context: Context) -> NSView {
        // SwiftUI may finish updating before AppKit inserts the view into its window.
        let view = AttachmentView(frame: .zero)
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.callback = callback
        context.coordinator.onMove = onMove
        context.coordinator.schedule(window: nsView.window)
    }

    final class Coordinator {
        var onMove: ((NSWindow?) -> Void)?
        var callback: (NSWindow?) -> Void
        private weak var lastWindow: NSWindow?
        private var tokens: [NSObjectProtocol] = []
        private var pendingCallback: DispatchWorkItem?
        private let callbackWorkGate = WorkItemGate()

        init(onMove: ((NSWindow?) -> Void)? = nil, callback: @escaping (NSWindow?) -> Void) {
            self.onMove = onMove
            self.callback = callback
        }

        func schedule(window: NSWindow?) {
            guard lastWindow !== window else { return }
            lastWindow = window
            onMove?(window)
            installObservers(for: window)
            fireCallbackDebounced(for: window)
        }

        private func fireCallbackDebounced(for window: NSWindow?, delay: TimeInterval = 0.05) {
            pendingCallback?.cancel()
            callbackWorkGate.cancel()
            pendingCallback = callbackWorkGate.schedule(after: delay) { [weak self, weak window] in
                guard let self else { return }
                callback(window)
            }
        }

        private func installObservers(for window: NSWindow?) {
            removeObservers()
            guard window != nil else { return }
            // Intentionally no extra observers; WindowState handles focus/title updates.
        }

        private func removeObservers() {
            for t in tokens {
                NotificationCenter.default.removeObserver(t)
            }
            tokens.removeAll()
            pendingCallback?.cancel()
            pendingCallback = nil
            callbackWorkGate.cancel()
        }

        deinit {
            removeObservers()
        }
    }
}
