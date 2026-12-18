import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension WindowOperatorPresence {
    func announce() async -> String {
        guard let target, Self.lookup(sessionID: target.sessionID) === self else { return "stale" }
        renewHere()
        guard let viewModel,
              let endpoint = viewModel.linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: target.tabID),
              endpoint.sessionID == target.sessionID, endpoint.workspaceID == target.workspaceID,
              endpoint.persistentBindingGeneration == target.bindingGeneration else { return "unavailable" }
        let generation = generation
        return await viewModel.linkExecutionRuntime.announceOperatorPresence(endpoint: endpoint) { [weak self] in
            guard let self else { return false }
            return self.generation == generation && self.target == target && state == "here"
                && Self.lookup(sessionID: endpoint.sessionID) === self
        }
    }
}

extension AgentSessionLinkExecutionRuntime {
    private static var announcingSessions: [UUID: UUID] = [:]

    private static func supportsPresence(_ session: TabSession) -> Bool {
        let agent = session.selectedAgent
        return agent == .codexExec || agent.usesClaudeNativeRuntime || agent.acpProviderID != nil
    }

    func operatorIsHere(for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID) -> Bool {
        guard commands.isAvailable(), !dispatchID.isHeadlessRun, Self.supportsPresence(session),
              let id = session.activeAgentSessionID,
              let presence = operatorPresenceLookup(id), presence.state == "here",
              let target = presence.target, target.tabID == session.tabID, sessions[target.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: target.tabID), endpoint.sessionID == id,
              endpoint.workspaceID == target.workspaceID, endpoint.persistentBindingGeneration == target.bindingGeneration
        else { return false }
        return true
    }

    func announceOperatorPresence(
        endpoint: DomainAgentSessionLinkEndpointIdentity, stillHere: @escaping @MainActor () -> Bool
    ) async -> String {
        guard commands.isAvailable(), let command = admit(endpoint: endpoint), stillHere() else { return "stale" }
        let session = command.writer.session
        let agent = session.selectedAgent
        guard Self.supportsPresence(session), session.pendingHandoff.providerSwitchDelivery == nil else { return "unavailable" }
        guard Self.announcingSessions[endpoint.sessionID] == nil else { return "busy" }
        let reservation = UUID()
        Self.announcingSessions[endpoint.sessionID] = reservation
        defer { Self.announcingSessions[endpoint.sessionID] = nil }

        let stop = AgentRunStartStopFence(session: session)
        var attempt: AgentRunOwnership?
        func current() -> Bool {
            !Task.isCancelled && Self.announcingSessions[endpoint.sessionID] == reservation
                && command.isCurrent && stillHere() && session.selectedAgent == agent
                && stop.permitsStart(of: session) && session.pendingHandoff.providerSwitchDelivery == nil
        }
        /// Before ownership transfers, repeat both idle gates. After transfer only our own
        /// active attempt is allowed; new composer work, interactions and wakes still win.
        func ready() -> Bool {
            guard current(), !session.hasLinkedWakeDraft, !session.isComposerSubmissionInFlight,
                  session.oversight.pendingAutoWake == nil, !session.oversight.autoWakeReevaluationOwed,
                  !session.mcpFollowUpRunPending, session.waitingPrompt == nil,
                  session.codexFallbackQueue.isEmpty, session.codexFallbackDispatchInFlight == nil,
                  agentSessionLinkPeriodicPreparationIsUnblocked(session) else { return false }
            if let attempt { return session.isCurrentRunAttemptForCurrentBinding(attempt) }
            return session.activeRunOwnership == nil && agentSessionLinkAutoWakeRoute(session) == .idleFollowUp
                && Self.agentSessionLinkPeriodicWakeSessionIsIdle(session)
        }
        guard ready() else { return current() ? "busy" : "stale" }
        let options = AgentDirectRunStartOptions(
            skipsSlashExpansion: true, ignoresPendingHandoff: true, stopFence: stop,
            externalInputFence: AgentDispatchFence(isOperatorAnnouncement: true, ready)
        )
        let recorder = AgentRunStartOutcomeRecorder(allowsStartup: ready, attemptStarted: { attempt = $0 })
        let observation = AgentRunDispatchObservation()
        recorder.dispatchObservation = observation
        let native = await startAgentRun(
            command: command, initialMessage: "", directStartOptions: options,
            startOutcome: recorder, providerSwitchPreparation: nil
        )
        if let native {
            if case .sent = native { return "started" }
        } else if recorder.outcome.didStart, attempt != nil, await observation.outcome() == .dispatched {
            return "started"
        }
        return current() ? "unavailable" : "stale"
    }
}
