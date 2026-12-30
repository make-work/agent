import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

extension AgentModeRunService {
    /// An open menu can survive a rebind, process replacement, or even a complete warm turn.
    struct ReconnectTarget: Equatable {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let provider: AgentProviderKind
        let controller: ObjectIdentifier
        let runID: UUID?
        let terminalID: UUID?
        let stopFence: AgentRunStartStopFence

        @AgentSessionActor
        init?(_ command: AgentSessionRuntimeStore.Command) {
            let session = command.writer.session
            guard command.isCurrent, session.provider == nil else { return nil }
            if let acp = session.acpController, session.selectedAgent.acpProviderID == acp.providerID,
               session.claudeController == nil, session.codexController == nil
            {
                controller = ObjectIdentifier(acp)
            } else if let claude = session.claudeController, session.selectedAgent.usesClaudeNativeRuntime,
                      session.acpController == nil, session.codexController == nil
            {
                controller = ObjectIdentifier(claude)
            } else if let codex = session.codexController, session.selectedAgent == .codexExec,
                      session.acpController == nil, session.claudeController == nil
            {
                controller = ObjectIdentifier(codex)
            } else {
                return nil
            }
            writer = command.identity
            provider = session.selectedAgent
            runID = session.runID
            terminalID = session.lastTerminalCommitRevision?.commitID
            stopFence = AgentRunStartStopFence(session: session)
        }
    }

    func canReconnect(_ target: ReconnectTarget, command: AgentSessionRuntimeStore.Command, owning claim: AgentSessionComposerSubmitClaim? = nil) -> Bool {
        let scope = command.writer.scope
        let session = command.writer.session
        guard scope.execution === self, ReconnectTarget(command) == target,
              scope.handoff.providerSwitchMutation == nil,
              let host = scope.executableHost, host.modelDestinationPolicy(for: session) != .blocked,
              scope.handoff.providerTransitionReadiness(session, ownsComposerClaim: claim != nil).isAdmissible(forcing: false),
              session.activeRunLiveness == nil, !session.hasBindingBlockingInteraction,
              session.pendingSupersedingTurnCompletions == 0, session.claudeSteeringFlushTask == nil,
              session.acpSteeringFlushTask == nil, !session.hasActiveClaudeCooperativeSettlementHolds(),
              session.codexNativeToolLiveness.inFlight.isEmpty, session.codexPendingTurnKind == nil,
              dependencies.codexCoordinator.pendingCodexStartsByTabID[session.tabID] == nil,
              session.codexAuthoritativeActiveTurn == nil, session.codexAnonymousActiveTurn == nil,
              session.codexPendingSteerLifecycleReconciliation == nil, session.codexPendingAuthRetryTurn == nil,
              session.codexFallbackHookGateOwnerBlocker == nil, session.codexFallbackSuccessorRetryTask == nil,
              session.codexFallbackSuccessorDispatchTask == nil else { return false }
        if let runID = session.runID,
           dependencies.activeAgentRunWaitQuery(runID) || scope.executableHost?.route.toolExecutionRuntime.hasActiveToolExecutions(runID: runID) == true
        {
            return false
        }
        if let listener = dependencies.claudeCoordinator.controllerListeners[session.tabID],
           listener.pendingProviderTurnID != nil || !listener.pendingApprovalIDs.isEmpty { return false }
        guard let claim else { return !session.isComposerSubmissionInFlight }
        return claim.command?.identity == target.writer && scope.submissions.isCurrent(claim)
    }

    /// Unlike Stop, reconnect publishes no terminal event and never consumes queued work. The
    /// caller holds the existing submit claim until the exact detached resources have drained.
    func reconnect(_ target: ReconnectTarget, claim: AgentSessionComposerSubmitClaim, presentationCurrent: () -> Bool) async -> Bool {
        guard let command = claim.command else { return false }
        let session = command.writer.session
        func current() -> Bool {
            !Task.isCancelled && presentationCurrent() && canReconnect(target, command: command, owning: claim)
        }
        guard current() else { return false }
        if let controller = session.acpController {
            guard let retirement = await controller.claimIdleRetirement(), current(),
                  session.acpController === controller, retirement.commit() else { return false }
            session.acpController = nil
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            await controller.shutdown()
            return true
        }
        let claudeRef = await session.claudeController?.currentSessionRef()
        guard current() else { return false }
        do {
            try await AgentSessionWorktreeRuntime.requireIdleProvider(session)
        } catch {
            // Unverified provider state (including an unreadable Codex thread) is not idle.
            return false
        }
        guard current() else { return false }
        // From here through detachment there is no suspension. Never clear tab state after await.
        if let controller = session.claudeController {
            let claude = dependencies.claudeCoordinator
            guard let detached = claude.detachClaudeController(
                controller, from: session, removeToolTracking: true, preservingAttemptEvents: false
            ) else { return false }
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            _ = claude.updateProviderSessionIDIfNeeded(claudeRef?.sessionID, for: session)
            await claude.retireClaudeController(detached, for: session, captureProviderSessionID: false)
        } else if let controller = session.codexController {
            let codex = dependencies.codexCoordinator
            codex.cancelCodexThreadNameSync(for: session.tabID)
            let tracking = codex.toolTrackingByTabID.removeValue(forKey: session.tabID)
            guard codex.invalidateCodexControllerForReconnect(
                session: session, expectedController: controller, source: "manual-reconnect",
                preserveFallbackQueue: true, beforeShutdown: { await tracking?.stopTracking() }
            ) else { return false }
            await codex.codexControllerRetirementReceipt(for: controller)?.waitForCompletion()
        } else {
            return false
        }
        return true
    }

    /// Stops the process of a chat whose provider is switched off, once the chat is idle. The
    /// conversation, its model and any unsent text stay. Call it when the switch goes off, and again
    /// whenever a run of the chat ends, because a running turn is left to finish.
    /// - Returns: Whether a process was stopped.
    @discardableResult
    func retireIdleProvider(of session: AgentTabSession, in scope: AgentSessionRuntimeStore.Scope) async -> Bool {
        func isSwitchedOff() -> Bool {
            session.selectedAgent.switchedOffMessage != nil
        }
        guard isSwitchedOff() else { return false }
        if let ended = session.lastTerminalCommitRevision {
            await terminalCommitBarrier.awaitTerminalTeardown(for: ended.ownership, lifecycle: session.runLifecycle)
        }
        await scope.continuation.drainPendingStarts(for: session)
        if let runID = session.runID {
            try? await scope.executableHost?.route.toolExecutionRuntime.awaitNoActiveToolExecutions(runID: runID)
        }
        // The user may have switched it back on meanwhile.
        guard isSwitchedOff(), let command = try? scope.admit(session: session),
              let target = ReconnectTarget(command), let links = scope.linkExecution,
              let claim = links.claimEmptyComposer(
                  sessionID: command.identity.sessionID, tabID: session.tabID, session: session
              ) else { return false }
        defer { links.releaseComposerSubmitClaim(claim) }
        return await reconnect(target, claim: claim, presentationCurrent: isSwitchedOff)
    }
}
