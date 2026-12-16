//
//  AppWindowOpener.swift
//  RepoPrompt
//
//  Created by Claude on 2025-01-15.
//
//  Singleton to store the SwiftUI openWindow action, enabling programmatic
//  window creation from non-SwiftUI contexts like WindowStatesManager.
//

import RepoPromptDesignSystem
import SwiftUI

/// Enables programmatic opening of new windows from non-SwiftUI contexts.
///
/// Each programmatic open passes a unique value to the new window. A window claims
/// only the intent for its own value, even when windows arrive out of order or after cancellation.
///
/// Usage:
/// 1. A SwiftUI view calls `install(openMainWindow:)` to register the action
/// 2. Non-SwiftUI code calls `openMainWindow(intent:)` to trigger window creation
@MainActor
final class AppWindowOpener: ObservableObject {
    static let shared = AppWindowOpener()
    let commandCenter: CommandCenterWindowOpener

    /// Unclaimed navigation intents older than this are discarded so a failed open cannot tag a later window.
    nonisolated static let pendingIntentLifetime: Duration = .seconds(20)

    private struct PendingIntent {
        let intent: MainWindowOpenIntent
        let expiresAt: ContinuousClock.Instant?
    }

    private var openMainWindowImpl: ((UUID) -> Void)?
    func installSceneActions(_ openWindow: OpenWindowAction) {
        installSceneActions(
            openMainWindow: { openWindow(id: "main", value: $0) },
            openCommandCenter: { openWindow(id: "command-center") }
        )
    }

    func installSceneActions(openMainWindow: @escaping (UUID) -> Void, openCommandCenter: @escaping () -> Void) {
        install(openMainWindow: openMainWindow)
        commandCenter.install(openCommandCenter)
    }

    @Published private(set) var pendingDockWindowRequestCount = 0
    private var queuedURLWindowInFlight = false
    @Published private(set) var pendingURLWindowRequest = false
    private var pendingIntents: [UUID: PendingIntent] = [:]
    private let clock = ContinuousClock()

    private init() {
        commandCenter = CommandCenterWindowOpener()
    }

    /// Installs the openWindow action from a SwiftUI view.
    /// MainWindowCommands supports zero-window startup; WindowContentView also installs on appearance.
    func install(openMainWindow: @escaping (UUID) -> Void) {
        openMainWindowImpl = openMainWindow

        let pendingRequestCount = pendingDockWindowRequestCount
        if pendingRequestCount > 0 { pendingDockWindowRequestCount = 0 }
        if pendingURLWindowRequest {
            pendingURLWindowRequest = false
            try? self.openMainWindow()
        }
        for _ in 0 ..< pendingRequestCount {
            try? self.openMainWindow()
        }
    }

    /// Requests a new, empty main window from the Dock menu or File ▸ New Workspace Window.
    /// Queues the request until SwiftUI has installed the window-opening action.
    func requestMainWindowFromDock() {
        requestEmptyMainWindow()
    }

    /// File ▸ New Workspace Window and Dock ▸ New Window. The window always opens on the workspace
    /// chooser (Default workspace) and never steals a saved window-restore entry.
    func requestEmptyMainWindow() {
        guard openMainWindowImpl != nil else {
            pendingDockWindowRequestCount += 1
            return
        }
        try? openMainWindow(intent: .empty)
    }

    func requestWindowForQueuedURLs(hasLiveWindows: Bool, hasPendingURLs: Bool) {
        guard !hasLiveWindows, hasPendingURLs, !queuedURLWindowInFlight else { return }
        queuedURLWindowInFlight = true
        if isAvailable {
            try? openMainWindow()
        } else {
            pendingURLWindowRequest = true
        }
    }

    func mainWindowRegistered() {
        queuedURLWindowInFlight = false
        if pendingURLWindowRequest { pendingURLWindowRequest = false }
    }

    /// Opens a new main window tagged with `intent`.
    /// - Throws: `WindowOpenError.openerUnavailable` if no action has been installed.
    func openMainWindow(intent: MainWindowOpenIntent = .empty) throws {
        guard let open = openMainWindowImpl else { throw WindowOpenError.openerUnavailable }
        // A returning native scene can still arrive while its replacement is opening.
        // Only the fresh request key proves cold origin, even after the slot times out.
        let requestID = UUID()
        if intent != .empty {
            let now = clock.now
            pendingIntents = pendingIntents.filter { $0.value.expiresAt.map { $0 > now } ?? true }
            let expiration: ContinuousClock.Instant? = if case .restore = intent { nil } else { now.advanced(by: Self.pendingIntentLifetime) }
            pendingIntents[requestID] = PendingIntent(intent: intent, expiresAt: expiration)
        }
        open(requestID)
    }

    /// Nil is SwiftUI's own launch/reopen window. A stale or cancelled scene value still
    /// represents a programmatic window and opens empty without consuming another request.
    func claimPendingIntent(for requestID: UUID?) -> MainWindowOpenIntent? {
        guard let requestID else { return nil }
        guard let pending = pendingIntents.removeValue(forKey: requestID),
              pending.expiresAt.map({ clock.now < $0 }) ?? true
        else { return .empty }
        return pending.intent
    }

    /// Abandons this open without changing the meaning of any other scene value.
    func discardPendingIntent(_ intent: MainWindowOpenIntent) {
        pendingIntents = pendingIntents.filter { $0.value.intent != intent }
    }

    /// Checks if the opener is ready to create windows.
    var isAvailable: Bool {
        openMainWindowImpl != nil
    }

    #if DEBUG
        init(commandCenter: CommandCenterWindowOpener) {
            self.commandCenter = commandCenter
        }

        func resetForTesting() {
            openMainWindowImpl = nil
            pendingDockWindowRequestCount = 0
            queuedURLWindowInFlight = false
            pendingURLWindowRequest = false
            pendingIntents.removeAll()
        }
    #endif
}

/// Errors that can occur when opening windows programmatically.
enum WindowOpenError: Error, LocalizedError {
    case openerUnavailable
    case timedOut

    var errorDescription: String? {
        switch self {
        case .openerUnavailable:
            "Window opener not available. No SwiftUI view has installed the openWindow action."
        case .timedOut:
            "The requested window did not open in time."
        }
    }
}

struct MainWindowCommands: Commands {
    let title: String
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var opener = AppWindowOpener.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(title) {
                opener.requestMainWindowFromDock()
            }
            .onChange(of: opener.pendingURLWindowRequest, initial: true) { _, _ in
                opener.installSceneActions(openWindow)
            }
            .onChange(of: opener.pendingDockWindowRequestCount, initial: true) { _, _ in
                opener.install { openWindow(id: "main", value: $0) }
            }
        }
    }
}
