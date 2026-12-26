import Combine
import Foundation

/// Per-window observation state for attention notifications. Held by `AgentModeViewModel` because
/// extensions cannot add stored properties.
@MainActor
final class AgentModeNotificationAttentionTracker {
    fileprivate var activeTabObserver: AnyCancellable?
    fileprivate var publishScheduled = false
    /// Emits a tab ID when a notification click asks the transcript to reveal its pending card.
    let revealRequests = PassthroughSubject<UUID, Never>()
}

/// Immutable value snapshot of live session attention metadata; ready for `AgentSessionDirectory`.
struct AgentAttentionSessionSnapshot: Equatable, Sendable {
    let tabID: UUID
    let activeAgentSessionID: UUID?
    let interaction: AgentPendingInteractionDescriptor?
    let turnMarker: String?
}

@MainActor
extension AgentModeViewModel {
    private static func w25_scheduleAttentionNotificationPublish(_ box: W25WeakViewModelBox) {
        box.value?.scheduleAttentionNotificationPublish()
    }

    /// Keeps one observer per live session inside `AgentSessionRuntimeHost`. Called from the
    /// `sessions` mutation hook for insertion, replacement, and removal.
    func syncAttentionNotificationObservers() {
        let tracker = notificationAttention
        let host = runtimeHost
        let box = W25WeakViewModelBox(self)
        Task {
            await host.w25SyncAttentionNotificationObservers {
                Task {
                    await Self.w25_scheduleAttentionNotificationPublish(box)
                }
            }
        }
        if tracker.activeTabObserver == nil, let promptManager {
            tracker.activeTabObserver = promptManager.$activeComposeTabID
                .removeDuplicates()
                .sink { _ in
                    Task {
                        NotificationService.shared.agentNotifications.visibilityMayHaveChanged()
                    }
                }
        }
        scheduleAttentionNotificationPublish()
    }

    func scheduleAttentionNotificationPublish() {
        guard !notificationAttention.publishScheduled else { return }
        notificationAttention.publishScheduled = true
        Task { [weak self] in
            self?.publishAttentionNotificationStates()
        }
    }

    func publishAttentionNotificationStates() {
        let host = runtimeHost
        Task { [weak self] in
            let snapshots = await host.w25AttentionSessionSnapshots(includeInteraction: true)
            guard let self else { return }
            publishAttentionNotificationStates(from: snapshots)
        }
    }

    func publishAttentionNotificationStates(from snapshots: [AgentAttentionSessionSnapshot]) {
        notificationAttention.publishScheduled = false
        let states: [AgentAttentionState]
        if !snapshots.isEmpty, let workspace = workspaceManager?.activeWorkspace {
            var validTabIDs = Set<UUID>()
            validTabIDs.reserveCapacity(workspace.composeTabs.count + workspace.stashedTabs.count)
            for tab in workspace.composeTabs {
                validTabIDs.insert(tab.id)
            }
            for stashed in workspace.stashedTabs {
                validTabIDs.insert(stashed.tab.id)
            }
            states = snapshots.compactMap { snapshot in
                guard validTabIDs.contains(snapshot.tabID) else { return nil }
                return makeAttentionNotificationState(for: snapshot, workspaceID: workspace.id)
            }
        } else {
            states = []
        }
        NotificationService.shared.agentNotifications.update(windowID: windowID, states: states)
    }

    func attentionNotificationState(tabID: UUID, includeInteraction: Bool) async -> AgentAttentionState? {
        guard let snapshot = await runtimeHost.w25AttentionSessionSnapshot(
            tabID: tabID,
            includeInteraction: includeInteraction
        ) else { return nil }
        return attentionNotificationState(for: snapshot)
    }

    func attentionNotificationState(for snapshot: AgentAttentionSessionSnapshot) -> AgentAttentionState? {
        guard let workspace = workspaceManager?.activeWorkspace else { return nil }
        let tabID = snapshot.tabID
        let tabIsInWorkspace = workspace.composeTabs.contains(where: { $0.id == tabID })
            || workspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        guard tabIsInWorkspace else { return nil }
        return makeAttentionNotificationState(for: snapshot, workspaceID: workspace.id)
    }

    private func makeAttentionNotificationState(
        for snapshot: AgentAttentionSessionSnapshot,
        workspaceID: UUID
    ) -> AgentAttentionState {
        let tabID = snapshot.tabID
        return AgentAttentionState(
            windowID: windowID,
            workspaceID: workspaceID,
            tabID: tabID,
            sessionID: snapshot.activeAgentSessionID,
            sessionName: resolvedSessionDisplayName(for: tabID),
            isMCPControlled: isMCPControlled(tabID: tabID),
            interaction: snapshot.interaction,
            turnMarker: snapshot.turnMarker
        )
    }

    /// Whether `tabID` (optionally a specific session incarnation) is the Agent Mode transcript on
    /// screen in this window. Window focus is checked by the caller.
    func isAgentSessionDisplayed(tabID: UUID, sessionID: UUID?) -> Bool {
        guard isAgentModeActive, currentTabID == tabID else { return false }
        guard let sessionID else { return true }
        if sidebarLiveSessionSnapshot(for: tabID)?.activeAgentSessionID == sessionID { return true }
        guard let projection = ui.sharedSession.current else { return false }
        return projection.tabID == tabID && projection.sessionID == sessionID
            && projection.transcript.snapshot != nil && projection.isCurrent()
    }
}
