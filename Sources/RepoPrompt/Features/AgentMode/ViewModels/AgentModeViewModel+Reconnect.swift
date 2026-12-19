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
              command.identity.workspaceID == workspaceID, command.writer.session.tabID == tabID,
              let target = AgentModeRunService.ReconnectTarget(command),
              let execution = command.writer.scope.execution else { return nil }
        let enabled = execution.canReconnect(target, command: command)
        return AgentReconnectAction(isEnabled: enabled) { [weak self] in
            guard enabled, let self, presentationCurrent(),
                  let command = try? runtimeCommand(sessionID: sessionID),
                  let execution = command.writer.scope.execution,
                  execution.canReconnect(target, command: command),
                  let claim = claimProviderLifecycleMutation(command.writer.session, allowsPendingStartWithdrawal: false)
            else { return false }
            defer { releaseComposerSubmitClaim(claim) }
            return await execution.reconnect(target, claim: claim) {
                presentationCurrent() && !self.hasDetachedClosingPresentation && !self.hasPreparedForWindowClose
                    && !self.workspaceSwitchInFlight && self.runtimeSessionStore === claim.scope
                    && self.workspaceManager?.activeWorkspaceID == workspaceID
                    && self.explicitActiveSessionID(for: tabID) == sessionID
            }
        }
    }
}
