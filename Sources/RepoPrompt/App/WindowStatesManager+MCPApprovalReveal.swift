import AppKit

/// Makes a connection approval answerable when no window can show its card.
///
/// This only brings the card on screen. The decision, its binding to one request, and the automatic
/// denial deadline all stay with `ServerController`.
extension WindowStatesManager {
    /// Last approval generation handled by each step. Generations only increase, so one value per
    /// step is enough to act once per request.
    struct MCPApprovalReveal {
        var notified: UInt64?
        var revealed: UInt64?
        var clicked: UInt64?
    }

    /// - Parameter reveal: Receives whether it may activate the app. Return triggers Allow on the card,
    ///   so only a user's own click may move keyboard focus to it. Returns `false` while a window is
    ///   already on its way, so a later host update can try again if that window never arrives.
    func updateMCPApprovalReveal(
        service: MCPService,
        hasVisibleHost: Bool,
        notify: (_ generation: UInt64) -> Void,
        withdraw: () -> Void,
        reveal: (_ activate: Bool) -> Bool
    ) {
        guard !isTerminating else { return }
        // Read first and act after: opening a window can re-enter the approval lock.
        var pending: UInt64?
        service.withPendingApprovalForAttention { pending = $0 }
        // This update may run after another request replaced the clicked one, which must not take focus.
        let activate = mcpApprovalReveal.clicked == pending
        mcpApprovalReveal.clicked = nil
        if let notified = mcpApprovalReveal.notified, notified != pending {
            mcpApprovalReveal.notified = nil
            withdraw()
        }
        guard let pending, !hasVisibleHost else { return }
        if mcpApprovalReveal.notified != pending {
            mcpApprovalReveal.notified = pending
            notify(pending)
        }
        if mcpApprovalReveal.revealed != pending, reveal(activate) {
            mcpApprovalReveal.revealed = pending
        }
    }

    /// An explicit click may reveal again, for example after the user closed the first window.
    /// - Parameter generation: The request the clicked notification was posted for.
    func revealWindowForClickedMCPApproval(generation: UInt64, service: MCPService) {
        var pending: UInt64?
        service.withPendingApprovalForAttention { pending = $0 }
        guard pending == generation else { return }
        mcpApprovalReveal.revealed = nil
        mcpApprovalReveal.clicked = generation
        scheduleMCPApprovalHostUpdate()
    }

    func updateLiveMCPApprovalReveal(hasVisibleHost: Bool) {
        updateMCPApprovalReveal(
            service: WindowState.sharedMCPService,
            hasVisibleHost: hasVisibleHost,
            notify: { NotificationService.shared.agentNotifications.postMCPApproval(generation: $0) },
            withdraw: { NotificationService.shared.agentNotifications.withdrawMCPApproval() },
            reveal: { revealWindowForMCPApproval(activate: $0) }
        )
    }

    /// Prefers a window the user already has. Opens a new one only when none exists or is coming.
    private func revealWindowForMCPApproval(activate: Bool) -> Bool {
        if MCPBackgroundModeCoordinator.shared.isBackgrounded {
            MCPBackgroundModeCoordinator.shared.restore(activate: activate)
            return true
        }
        if let window = allWindows.last(where: { !$0.isClosing && $0.nsWindow != nil })?.nsWindow {
            MCPBackgroundModeCoordinator.present(window, activate: activate)
            return true
        }
        // The opener never activates the app. A click already did that before asking for the window.
        guard !AppWindowOpener.shared.isOpeningMainWindow else { return false }
        return AppWindowOpener.shared.requestFirstMainWindow(in: self)
    }
}
