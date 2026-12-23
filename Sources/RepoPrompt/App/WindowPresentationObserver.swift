import AppKit
import SwiftUI

/// Reports once, when the window that contains this view is actually visible on screen.
struct WindowPresentationObserver: NSViewRepresentable {
    let onPresented: () -> Void

    func makeNSView(context _: Context) -> ObserverView {
        ObserverView(onPresented: onPresented)
    }

    func updateNSView(_: ObserverView, context _: Context) {}

    final class ObserverView: NSView {
        private var onPresented: (() -> Void)?
        private let isPresented: @MainActor (NSWindow) -> Bool

        init(onPresented: @escaping () -> Void, isPresented: @escaping @MainActor (NSWindow) -> Bool = WindowPresentationVisibility.sample) {
            self.onPresented = onPresented
            self.isPresented = isPresented
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window, onPresented != nil else { return }
            for name in WindowPresentationVisibility.windowNotifications {
                NotificationCenter.default.addObserver(self, selector: #selector(sample), name: name, object: window)
            }
            sample()
        }

        @objc private func sample() {
            guard let window, let report = onPresented, isPresented(window) else { return }
            onPresented = nil
            NotificationCenter.default.removeObserver(self)
            report()
        }
    }
}
