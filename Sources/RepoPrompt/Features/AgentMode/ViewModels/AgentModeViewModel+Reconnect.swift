import AppKit
import RepoPromptAgentRuntime

struct AgentReconnectAction {
    static let title = "Reconnect Agent"
    static let help = "Disconnect this idle agent. Your next message starts a new process and resumes the conversation where supported."
    let isEnabled: Bool
    let reconnect: @MainActor () async -> Bool

    @MainActor
    func perform() {
        guard isEnabled else { return }
        Task { if await !reconnect() { NSSound.beep() } }
    }
}

extension AgentModeViewModel {
    /// Resolve lazily at menu opening; a background row must never address the focused tab.
    func reconnectAction(
        tabID: UUID, sessionID: UUID, workspaceID: UUID,
        presentationCurrent: @escaping @MainActor () -> Bool
    ) -> AgentReconnectAction? {
        let host = runtimeHost
        guard !hasDetachedClosingPresentation, !hasPreparedForWindowClose, !workspaceSwitchInFlight,
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID],
              snapshot.activeAgentSessionID == sessionID,
              let candidate = snapshot.reconnectCandidate
        else { return nil }
        return AgentReconnectAction(isEnabled: candidate.isEnabled) { [weak self, weak host] in
            guard candidate.isEnabled, let self, let host, runtimeHost === host else { return false }
            return await host.w25_executeReconnect(
                candidate.target,
                tabID: tabID,
                sessionID: sessionID,
                workspaceID: workspaceID,
                isPresentationCurrent: { [weak self, weak host] in
                    guard let self, let host else { return false }
                    return presentationCurrent() && !hasDetachedClosingPresentation && !hasPreparedForWindowClose
                        && !workspaceSwitchInFlight && runtimeHost === host
                        && workspaceManager?.activeWorkspaceID == workspaceID
                        && explicitActiveSessionID(for: tabID) == sessionID
                }
            )
        }
    }
}
