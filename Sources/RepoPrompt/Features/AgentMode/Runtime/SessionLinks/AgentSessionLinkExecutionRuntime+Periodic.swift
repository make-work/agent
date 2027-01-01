import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

private struct PeriodicReconcileGate {
    var cancelled = false
    var scheduledToken: UUID?
    var task: Task<Void, Never>?
}

extension AgentSessionLinkExecutionRuntime {
    static let periodicWakeMessage = "[Periodic wake-up. Perform only checks or follow-ups previously requested by the user. If none are due, take no action and return to idle.]"
    static let oracleFinishedWakeMessage = "[Background Oracle finished. Collect it and continue the work it was for.]"

    static func agentSessionLinkPeriodicWakeSessionIsIdle(_ session: TabSession) -> Bool {
        AgentSessionLinkDeliveryReadiness.periodicWakeSessionIsIdle(session)
    }

    func agentSessionLinkPeriodicWakeIsEligible(
        _ session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        ignoresAutomaticWakePause: Bool = false,
        forOracle: Bool? = nil
    ) -> Bool {
        let attempt = session.oversight.pendingAutoWake
        let isForOracle = forOracle ?? (attempt?.isOracleFinished == true)
        guard agentSessionLinkPeriodicWakeIsPermitted(session, endpoint: endpoint, ignoresAutomaticWakePause: ignoresAutomaticWakePause),
              isForOracle || session.oversight.periodicIdleWakeEnabled
        else { return false }
        if isForOracle {
            // While its input goes out, the results it was started for are already told.
            return attempt?.phase == .dispatching
                || (!session.hasLinkedWakeDraft && session.wantsOracleWake(attempt?.wakeID))
        }
        guard session.oversight.periodicIdleWakeRequiresOversight else { return true }
        guard let context = agentSessionLinkPromptContext(for: session),
              context.epoch.endpoint == endpoint, context.epoch.allowsSupplement
        else { return false }
        return !context.inventory.isEmpty
    }

    /// What both wakes need, whether or not this chat has Keep-alive on or an Oracle result left.
    func agentSessionLinkPeriodicWakeIsPermitted(
        _ session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity, ignoresAutomaticWakePause: Bool = false
    ) -> Bool {
        (ignoresAutomaticWakePause || !automaticWakeAdmissionPaused)
            && !session.claudeContextBlocksAutoWake
            && session.permitsBoundOperationAndSave
            && admit(endpoint: endpoint)?.writer.session === session
            && agentSessionLinkPeriodicObserverIsLive(endpoint)
    }

    func agentSessionLinkPeriodicInventoryDidChange(for endpoint: DomainAgentSessionLinkEndpointIdentity) {
        guard sessions[endpoint.tabID]?.oversight.periodicIdleWakeRequiresOversight == true else { return }
        agentSessionLinkReconcilePeriodicWake(for: endpoint)
    }

    /// Starts the turn for a finished Oracle, or waits until this chat can take one. The endpoint is
    /// read here, because a provider switch changes it while the Oracle runs.
    func agentSessionLinkReconcileOracleWake(_ session: TabSession) {
        guard session.wantsOracleWake(), sessions[session.tabID] === session,
              let endpoint = agentSessionLinkObserverEndpoint(tabID: session.tabID) else { return }
        agentSessionLinkReconcilePeriodicWake(for: endpoint)
    }

    /// Excludes this producer's own active run and composer claim.
    func agentSessionLinkPeriodicPreparationIsUnblocked(_ session: TabSession) -> Bool {
        session.permitsBoundOperationAndSave && !session.terminalCommitInProgress
            && !session.isChangingExecutionLocation && !session.isPreparingInitialWorktree
            && !session.selfCompactState.blocksAutomaticWake
            && !session.hasDirectFollowUps && session.pendingInstructions.isEmpty && session.pendingACPSteeringInstructions.isEmpty
            && session.pendingClaudeSteeringInstructions.isEmpty
            && session.pendingAskUser == nil && session.pendingUserInputRequest == nil
            && session.pendingApproval == nil && session.pendingPermissionsRequest == nil
            && session.pendingMCPElicitationRequest == nil && session.pendingApplyEditsReview == nil
            && session.pendingWorktreeMergeReview == nil && !session.hasPendingCodexHookReviewWait
            && session.instructionContinuation == nil
    }

    func agentSessionLinkReconcilePeriodicWake(for endpoint: DomainAgentSessionLinkEndpointIdentity) {
        guard let session = sessions[endpoint.tabID] else { return }
        if session.oversight.periodicEndpoint == nil, session.oversight.pendingAutoWake?.isPeriodic != true,
           automaticWakeAdmissionPaused { return }
        guard agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint else {
            if session.oversight.periodicEndpoint == endpoint {
                session.oversight.retirePeriodicScheduling()
                agentSessionLinkReconcileOracleWake(session)
            }
            return
        }
        agentSelfCompactSettleStaleParkedNote(session)
        agentSessionLinkReleasePeriodicACPContinuationSlot(for: session)
        // Retain settlement for a live producer, but don't subscribe to readiness or arm timers
        // for a paused chat, including one restored while the app-wide pause is already set.
        if session.oversight.pendingAutoWake?.isPeriodic != true, automaticWakeAdmissionPaused {
            if session.oversight.periodicEndpoint != nil { session.oversight.retirePeriodicScheduling() }
            return
        }
        if session.oversight.periodicEndpoint != endpoint {
            session.oversight.retirePeriodicScheduling()
            session.oversight.periodicEndpoint = endpoint
        }
        if session.oversight.periodicObservation == nil,
           session.oversight.periodicIdleWakeEnabled || session.oversight.pendingAutoWake?.isPeriodic == true
           || session.wantsOracleWake()
        {
            let gate = OSAllocatedUnfairLock(initialState: PeriodicReconcileGate())
            // A cleared draft is the one change that can let an Oracle's wake start without a readiness change.
            let subscription = session.monitorReadinessChangePublisher
                .merge(with: session.operatorPresenceOccupancySignal)
                .sink { [weak self, weak session] _ in
                    let token = gate.withLock { state -> UUID? in
                        guard !state.cancelled, state.scheduledToken == nil else { return nil }
                        let token = UUID()
                        state.scheduledToken = token
                        return token
                    }
                    guard let token else { return }
                    let task = Task { [weak self, weak session] in
                        let active = gate.withLock { state -> Bool in
                            if state.scheduledToken == token {
                                state.scheduledToken = nil
                                state.task = nil
                            }
                            return !state.cancelled
                        }
                        guard active, !Task.isCancelled,
                              let self, let session, sessions[endpoint.tabID] === session else { return }
                        agentSessionLinkReconcilePeriodicWake(for: endpoint)
                    }
                    let cancelNow = gate.withLock { state -> Bool in
                        guard !state.cancelled else { return true }
                        if state.scheduledToken == token { state.task = task }
                        return false
                    }
                    if cancelNow { task.cancel() }
                }
            session.oversight.periodicObservation = AnyCancellable {
                let task = gate.withLock { state -> Task<Void, Never>? in
                    state.cancelled = true
                    state.scheduledToken = nil
                    let pending = state.task
                    state.task = nil
                    return pending
                }
                task?.cancel()
                subscription.cancel()
            }
        }
        if session.oversight.pendingAutoWake == nil, let owner = session.oracleBackgroundOwner, session.wantsOracleWake(),
           Self.agentSessionLinkPeriodicWakeSessionIsIdle(session),
           agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint, forOracle: true)
        {
            let wakeID = reservePeriodicWake(session, endpoint: endpoint, basis: .oracleFinished)
            OracleBackgroundInvocationRegistry.shared.markAttempted(owner, wakeID: wakeID)
            return
        }
        // A busy observer cannot start an idle span, but an owned periodic producer still needs
        // eligibility-loss settlement and the continuation handling above.
        if session.oversight.pendingAutoWake?.isPeriodic != true,
           !Self.agentSessionLinkPeriodicWakeSessionIsIdle(session)
        {
            session.oversight.invalidatePeriodicIdleSpan()
            if !session.oversight.periodicIdleWakeEnabled, !session.wantsOracleWake() {
                session.oversight.periodicObservation = nil
            }
            return
        }
        guard agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint) else {
            session.oversight.invalidatePeriodicIdleSpan()
            if let attempt = session.oversight.pendingAutoWake,
               attempt.isPeriodic, attempt.phase != .cancelledBeforeDispatch
            { cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost) }
            if !session.oversight.periodicIdleWakeEnabled, session.oversight.pendingAutoWake?.isPeriodic != true,
               !session.wantsOracleWake()
            {
                session.oversight.periodicObservation = nil
            }
            return
        }
        guard Self.agentSessionLinkPeriodicWakeSessionIsIdle(session) else {
            session.oversight.invalidatePeriodicIdleSpan()
            return
        }
        let clock = session.oversight.snoozeClock
        let baseline = session.oversight.periodicIdleSince ?? clock.now()
        session.oversight.periodicIdleSince = baseline
        let deadline = baseline.advanced(by: .seconds(
            AgentSessionLinkPeriodicWakeInterval.normalized(session.oversight.periodicIdleWakeIntervalSeconds)
        ))
        guard session.oversight.periodicDeadline != deadline else { return }
        session.oversight.periodicDeadlineTask?.cancel()
        let token = UUID()
        session.oversight.periodicDeadline = deadline
        session.oversight.periodicDeadlineToken = token
        session.oversight.periodicDeadlineTask = Task { [weak self] in
            do { try await clock.sleepUntil(deadline) } catch { return }
            guard !Task.isCancelled else { return }
            self?.agentSessionLinkPeriodicWakeDeadline(endpoint: endpoint, token: token, deadline: deadline)
        }
    }

    func agentSessionLinkPeriodicWakeDeadline(
        endpoint: DomainAgentSessionLinkEndpointIdentity, token: UUID, deadline: ContinuousClock.Instant
    ) {
        guard let session = sessions[endpoint.tabID],
              agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              session.oversight.periodicDeadlineToken == token,
              session.oversight.periodicDeadline == deadline else { return }
        guard session.oversight.snoozeClock.now() >= deadline else {
            session.oversight.periodicDeadline = nil
            agentSessionLinkReconcilePeriodicWake(for: endpoint)
            return
        }
        session.oversight.invalidatePeriodicIdleSpan()
        guard agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint),
              Self.agentSessionLinkPeriodicWakeSessionIsIdle(session),
              session.oversight.pendingAutoWake == nil else { return }
        _ = reservePeriodicWake(session, endpoint: endpoint, basis: .periodic)
    }

    private func reservePeriodicWake(
        _ session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        basis: AgentSessionLinkWakeAdmissionDecision.Basis
    ) -> UUID {
        session.oversight.invalidatePeriodicIdleSpan()
        let attempt = AgentSessionLinkAutoWakeAttempt(
            wakeID: UUID(), observerEndpoint: endpoint,
            queueEpoch: nil, queueRevision: 0, wakeFingerprint: nil,
            admissionBasis: basis, attemptedFingerprint: nil,
            physicalOutcome: .notAttempted, phase: .scheduled, task: nil,
            stopFence: AgentRunStartStopFence(session: session)
        )
        session.oversight.pendingAutoWake = attempt
        agentSessionLinkScheduleAutoWakeReevaluation(wakeID: attempt.wakeID, endpoint: endpoint)
        return attempt.wakeID
    }

    func agentSessionLinkPeriodicProducerHasSettled(_ session: TabSession) -> Bool {
        guard let attempt = session.oversight.pendingAutoWake, attempt.isPeriodic,
              attempt.periodicStartReturned else { return false }
        // A startup refusal can have no producer, but missing capture never proves an active run
        // harmless. Late ACP startup installs its task even when the reservation was cancelled.
        if attempt.periodicProducerTask == nil, attempt.periodicProducerDispatchID == nil {
            return !session.runState.isActive && !session.terminalCommitInProgress
        }
        guard !session.runState.isActive,
              !session.terminalCommitInProgress,
              session.codexFallbackQueue.isEmpty, session.codexFallbackDispatchInFlight == nil,
              session.codexFallbackPumpTask == nil else { return false }
        return true
    }

    /// Uses the shared reservation, physical hooks and finalizer, but never a waiting continuation.
    func agentSessionLinkRunPeriodicAttempt(_ attempt: AgentSessionLinkAutoWakeAttempt, session: TabSession) async {
        let endpoint = attempt.observerEndpoint
        let message = attempt.isOracleFinished ? Self.oracleFinishedWakeMessage : Self.periodicWakeMessage
        guard session.oversight.pendingAutoWake?.wakeID == attempt.wakeID else { return }
        guard !automaticWakeAdmissionPaused, let command = admit(endpoint: endpoint), command.writer.session === session,
              !session.runState.isActive, session.runState != .waitingForUser,
              !session.mcpFollowUpRunPending, !session.hasActiveCodexHookGateOperation,
              agentSessionLinkPeriodicPreparationIsUnblocked(session),
              session.codexFallbackQueue.isEmpty, session.codexFallbackDispatchInFlight == nil,
              let target = makeComposerSubmitTarget(tabID: endpoint.tabID, session: session),
              target.route == .existingAgentSession,
              target.expectedSourceAgentSessionID == endpoint.sessionID
        else {
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            return
        }
        let submission = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
        )
        guard let claim = claimComposerSubmitAttempt(submission) else {
            cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            return
        }
        let switchPreparation: ProviderSwitchSendPreparation?
        switch await providerSwitchSendAdmission(
            session: session, input: message, skipsAugmentation: true,
            isCurrent: { !self.automaticWakeAdmissionPaused && command.isCurrent && self.composerSubmitClaimIsCurrent(claim)
                && session.oversight.pendingAutoWake?.wakeID == attempt.wakeID
                && (attempt.stopFence?.permitsStart(of: session) ?? true)
            }
        ) {
        case let .success(preparation): switchPreparation = preparation
        case .failure:
            releaseComposerSubmitClaim(claim)
            // A pause can replace the reservation while provider preparation is suspended.
            if session.oversight.pendingAutoWake?.wakeID == attempt.wakeID {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .requiredClaimUnavailable)
            }
            return
        }
        guard command.isCurrent, var current = session.oversight.pendingAutoWake,
              current.wakeID == attempt.wakeID, current.phase == .scheduled,
              agentSessionLinkPeriodicWakeIsEligible(session, endpoint: endpoint)
        else {
            releaseComposerSubmitClaim(claim)
            if session.oversight.pendingAutoWake?.wakeID == attempt.wakeID {
                cancelAgentSessionLinkAutoWake(for: endpoint, reason: .eligibilityLost)
            }
            return
        }
        current.phase = .preparingDispatch
        current.periodicComposerAttemptID = submission.id
        session.oversight.pendingAutoWake = current
        _ = await startAgentRun(
            command: command,
            initialMessage: message,
            directStartOptions: .periodicWake(wakeID: attempt.wakeID, stopFence: attempt.stopFence),
            providerSwitchPreparation: switchPreparation
        )
        if var current = session.oversight.pendingAutoWake, current.wakeID == attempt.wakeID {
            current.periodicStartReturned = true
            session.oversight.pendingAutoWake = current
        }
        releaseComposerSubmitClaim(claim)
        await agentSessionLinkAwaitPhysicalDispatchSettlement(wakeID: attempt.wakeID, endpoint: endpoint)
    }
}
