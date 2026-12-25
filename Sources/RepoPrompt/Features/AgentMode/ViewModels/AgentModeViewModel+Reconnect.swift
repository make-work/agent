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
        guard !hasDetachedClosingPresentation, !hasPreparedForWindowClose, !workspaceSwitchInFlight,
              let command = try? runtimeCommand(sessionID: sessionID),
              let candidate = runtimeSessionStore.administration.resolveReconnectCandidate(
                  command: command, tabID: tabID, workspaceID: workspaceID
              ) else { return nil }
        return AgentReconnectAction(isEnabled: candidate.isEnabled) { [weak self] in
            guard candidate.isEnabled, let self, presentationCurrent(),
                  let command = try? runtimeCommand(sessionID: sessionID)
            else { return false }
            let scope = command.writer.scope
            return await runtimeSessionStore.administration.executeReconnect(
                candidate.target,
                command: command,
                claimMutation: { [weak self] session in
                    self?.claimProviderLifecycleMutation(session, allowsPendingStartWithdrawal: false)
                },
                releaseClaim: { [weak self] claim in
                    self?.releaseComposerSubmitClaim(claim)
                },
                isStillCurrent: { [weak self] in
                    guard let self else { return false }
                    return presentationCurrent() && !hasDetachedClosingPresentation && !hasPreparedForWindowClose
                        && !workspaceSwitchInFlight && runtimeSessionStore === scope
                        && workspaceManager?.activeWorkspaceID == workspaceID
                        && explicitActiveSessionID(for: tabID) == sessionID
                }
            )
        }
    }
}
