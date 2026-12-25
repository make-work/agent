import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

/// Coalesced, strictly ordered bridge from session-actor detached notifications to `@MainActor`
/// `AgentNotificationCoordinator`. Never touches `NotificationService.shared` off the main actor.
private final class DetachedNotificationRelay: Sendable {
    private struct State: Sendable {
        var pendingStates: [AgentAttentionState]?
        var hasScheduledFlush = false
        var isCleared = false
    }

    private let projectionID = UUID()
    private let suppliedCoordinator: AgentNotificationCoordinator?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(coordinator: AgentNotificationCoordinator?) {
        suppliedCoordinator = coordinator
    }

    func postOutcome(_ outcome: AgentTurnOutcomeNotification, for snapshot: AgentAttentionState) {
        let shouldPost = state.withLock { !$0.isCleared }
        guard shouldPost else { return }
        let coordinator = suppliedCoordinator
        Task {
            await MainActor.run {
                let target = coordinator ?? NotificationService.shared.agentNotifications
                target.postTurnOutcome(outcome, for: snapshot)
            }
        }
    }

    func updateStates(_ states: [AgentAttentionState]) {
        let shouldSchedule = state.withLock { state -> Bool in
            guard !state.isCleared else { return false }
            state.pendingStates = states
            guard !state.hasScheduledFlush else { return false }
            state.hasScheduledFlush = true
            return true
        }
        if shouldSchedule {
            scheduleFlush()
        }
    }

    func clear() {
        let shouldSchedule = state.withLock { state -> Bool in
            state.isCleared = true
            state.pendingStates = []
            guard !state.hasScheduledFlush else { return false }
            state.hasScheduledFlush = true
            return true
        }
        if shouldSchedule {
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        let coordinator = suppliedCoordinator
        let projectionID = projectionID
        Task { [self] in
            while let states = state.withLock({ state -> [AgentAttentionState]? in
                guard let next = state.pendingStates else {
                    state.hasScheduledFlush = false
                    return nil
                }
                state.pendingStates = nil
                return next
            }) {
                await MainActor.run {
                    let target = coordinator ?? NotificationService.shared.agentNotifications
                    target.updateDetachedScope(projectionID, states: states)
                }
            }
        }
    }
}

extension AgentSessionRuntimeStore.Scope {
    /// Legacy retirement must not turn close-cancels-run into background notifications. The
    /// independent host's later presentation-only detach will deliberately keep its sink installed.
    func removeDetachedNotificationSink() {
        presentation.detachedSink = nil
        detachedNotificationCleanup?()
        detachedNotificationCleanup = nil
    }

    /// Host composition installs once. Only exact, unpresented objects publish app notifications;
    /// the ordinary VM sink retains all existing notification policy while attached. A host may
    /// supply a canonical name reader; the fallback never reaches into optional VM state.
    func installDetachedNotificationSink(
        routeID: Int,
        coordinator suppliedCoordinator: AgentNotificationCoordinator? = nil,
        displayName: @escaping @AgentSessionActor (AgentTabSession) -> String = { _ in "Agent" }
    ) {
        guard detachedNotificationCleanup == nil else { return }
        let relay = DetachedNotificationRelay(coordinator: suppliedCoordinator)
        let state: @AgentSessionActor (AgentTabSession, Bool) -> AgentAttentionState? = { [weak self] session, interaction in
            guard let self, sessions[session.tabID] === session,
                  !presentation.hasPresenter(for: session),
                  let binding = session.persistentSessionBindingIdentity, let workspaceID = binding.workspaceID
            else { return nil }
            return AgentAttentionState(
                windowID: routeID, workspaceID: workspaceID, tabID: session.tabID,
                sessionID: binding.sessionID, sessionName: displayName(session),
                isMCPControlled: session.mcpControlContext != nil,
                interaction: interaction ? AgentPendingInteractionDescriptor.make(from: session) : nil,
                turnMarker: interaction ? nil : AgentNotificationTurnMarker.make(from: session)
            )
        }
        presentation.detachedSink = .init(
            turnComplete: { session in
                guard let snapshot = state(session, false) else { return }
                let preview = AgentTranscriptIO.latestAssistantPreviewText(from: session.transcript)
                relay.postOutcome(.completed(preview: preview), for: snapshot)
            },
            turnFailed: { session, error in
                guard let snapshot = state(session, false) else { return }
                relay.postOutcome(.failed(message: error), for: snapshot)
            },
            stateChanged: { [weak self] in
                let states = self?.sessions.values.sorted { $0.tabID.uuidString < $1.tabID.uuidString }
                    .compactMap { state($0, true) } ?? []
                relay.updateStates(states)
            }
        )
        detachedNotificationCleanup = {
            relay.clear()
        }
        presentation.refreshDetachedState()
    }
}
