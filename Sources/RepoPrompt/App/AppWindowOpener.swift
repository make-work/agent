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
    /// Expires with its intent, so a first window that never arrives cannot block every later request.
    private var firstWindowDeadline: ContinuousClock.Instant?
    @Published private(set) var pendingURLWindowRequest = false
    private var pendingIntents: [UUID: PendingIntent] = [:]
    var retainingLaunchIntents = false
    private let currentTime: () -> ContinuousClock.Instant

    private init() {
        currentTime = { ContinuousClock.now }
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
            openFirstMainWindow()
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

    func requestWindowForQueuedURLs(in manager: WindowStatesManager) {
        guard !manager.pendingURLs.isEmpty else { return }
        requestFirstMainWindow(in: manager)
    }

    /// - Returns: `false` when a window already exists or restore may still bring one.
    @discardableResult
    func requestFirstMainWindow(in manager: WindowStatesManager) -> Bool {
        // Includes provisional scenes and unclaimed slots, even before the first attachment.
        guard !manager.isTerminating,
              manager.restoreCoordinator.phase != .idle || AppLaunchConfiguration.current.suppressesWindowRestore,
              manager.routingInventoryComplete, manager.routingSceneCount == 0 else { return false }
        requestFirstMainWindow()
        return true
    }

    func requestWindowForQueuedURLs(hasLiveWindows: Bool, hasPendingURLs: Bool) {
        guard !hasLiveWindows, hasPendingURLs else { return }
        requestFirstMainWindow()
    }

    /// Everything that needs a first window shares one request, and any window that registers
    /// before it opens satisfies it.
    func requestFirstMainWindow() {
        if let firstWindowDeadline, firstWindowDeadline > currentTime() { return }
        if isAvailable {
            openFirstMainWindow()
        } else {
            pendingURLWindowRequest = true
        }
    }

    private func openFirstMainWindow() {
        firstWindowDeadline = currentTime().advanced(by: Self.pendingIntentLifetime)
        do { try openMainWindow() } catch { firstWindowDeadline = nil }
    }

    func mainWindowRegistered() {
        firstWindowDeadline = nil
        if pendingURLWindowRequest { pendingURLWindowRequest = false }
    }

    /// Opens a new main window tagged with `intent`.
    /// - Throws: `WindowOpenError.openerUnavailable` if no action has been installed.
    func openMainWindow(intent: MainWindowOpenIntent = .empty) throws {
        guard let open = openMainWindowImpl else { throw WindowOpenError.openerUnavailable }
        // A returning native scene can still arrive while its replacement is opening.
        // Only the fresh request key proves cold origin, even after the slot times out.
        let requestID = UUID()
        let now = currentTime()
        // During restore an expired token is still evidence that the scene was issued here.
        if !retainingLaunchIntents {
            pendingIntents = pendingIntents.filter { $0.value.expiresAt.map { $0 > now } ?? true }
        }
        let expiration: ContinuousClock.Instant?
        switch intent {
        case .restore: expiration = nil
        case .empty, .mcp: expiration = now.advanced(by: Self.pendingIntentLifetime)
        case .nativeRestored, .expiredProgrammatic: preconditionFailure("Only issued intents can open windows")
        }
        pendingIntents[requestID] = PendingIntent(intent: intent, expiresAt: expiration)
        open(requestID)
    }

    /// An unknown value is only a candidate. The saved key index decides whether it matches.
    func pendingIntent(for key: UUID) -> MainWindowOpenIntent? {
        guard let pending = pendingIntents[key] else { return nil }
        if pending.intent == .empty { return .empty }
        if let expiry = pending.expiresAt, currentTime() >= expiry { return .expiredProgrammatic }
        return pending.intent
    }

    func claimPendingIntent(for requestID: UUID?) -> MainWindowOpenIntent? {
        guard let requestID else { return nil }
        guard let intent = pendingIntent(for: requestID) else { return .nativeRestored }
        pendingIntents.removeValue(forKey: requestID)
        return intent
    }

    /// Abandons this open without changing the meaning of any other scene value.
    func discardPendingIntent(_ intent: MainWindowOpenIntent) {
        for (id, pending) in pendingIntents where pending.intent == intent {
            pendingIntents[id] = PendingIntent(intent: .expiredProgrammatic, expiresAt: pending.expiresAt)
        }
    }

    /// Checks if the opener is ready to create windows.
    var isAvailable: Bool {
        openMainWindowImpl != nil
    }

    /// Read-only check for any queued, in-flight, or retained main-window request,
    /// including expired or discarded tokens.
    var hasPendingMainWindowRequest: Bool {
        !pendingIntents.isEmpty || pendingDockWindowRequestCount > 0 || pendingURLWindowRequest || firstWindowDeadline != nil
    }

    /// Expired requests do not count, so a window that never arrived cannot hold back a later one.
    /// Restores never expire and are gated by the restore phase instead.
    var isOpeningMainWindow: Bool {
        let now = currentTime()
        return pendingDockWindowRequestCount > 0 || pendingURLWindowRequest || pendingIntents.values.contains { pending in
            pending.intent != .expiredProgrammatic && pending.expiresAt.map { $0 > now } ?? false
        }
    }

    #if DEBUG
        init(
            commandCenter: CommandCenterWindowOpener,
            currentTime: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
        ) {
            self.commandCenter = commandCenter
            self.currentTime = currentTime
        }

        func resetForTesting() {
            openMainWindowImpl = nil
            pendingDockWindowRequestCount = 0
            firstWindowDeadline = nil
            pendingURLWindowRequest = false
            retainingLaunchIntents = false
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
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var shortcutDisplay = GlobalKeyboardShortcutsCoordinator.shared.bindingDisplay

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(shortcutDisplay.title("New Workspace Window", for: .newWorkspaceWindow)) {
                AppWindowOpener.shared.requestMainWindowFromDock()
            }
            .onChange(of: true, initial: true) { _, _ in
                AppWindowOpener.shared.installSceneActions(openWindow)
            }
        }
    }
}
