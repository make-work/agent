import Foundation
import OSLog
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// The one provider switch, for a person, an agent and Agents Map. It never stops a run and sends nothing.
extension AgentSessionHandoffRuntime {
    /// An agent may not widen its access by switching. A person may.
    enum SwitchOrigin { case user, agent }

    /// Replacements for provider work that tests cannot run.
    struct SwitchOverrides {
        var idleProbe: (@AgentSessionActor (AgentTabSession) async throws -> Void)?
        var idleExpiry: (@Sendable () async -> Void)?
        var retirement: (@AgentSessionActor (AgentTabSession) async -> Void)?
        var beforeHandover: (@AgentSessionActor () async -> Void)?
        var beforeSave: (@AgentSessionActor (AgentTabSession) -> Void)?
    }

    /// A person's choice in the picker. A busy chat keeps the pick until its turn ends, and messages queued for it wait too.
    /// A newer pick replaces one that still waits or runs. A failed switch explains itself in the chat it was made in.
    /// The chat has the pick when this returns, so a Return pressed next can't overtake it. The task ends with the switch.
    func applyPick(
        _ pick: AgentProviderPick, tabID: UUID, binding: AgentSessionRestorationBindingToken?,
        overrides: SwitchOverrides = .init(), admission: AgentSessionRuntimeHost.W25QueueAdmission? = nil
    ) -> Task<Void, Never>? {
        guard let owner = scope, let session = owner.sessions[tabID], session.currentRestorationBindingToken == binding,
              (try? owner.admit(session: session)) != nil else { return nil }
        _ = AgentSessionRunStartRuntime.retireTimedOutManagedStop(for: session)
        if !isBusy(session), session.pendingProviderPick == nil {
            // A failed turn left these behind. No turn will take them, and they were not written for this provider.
            owner.executableHost?.w25ReturnQueuedMessages(in: session)
        }
        if case let .refused(reason) = pickReadiness(session) {
            explain(reason, of: pick, in: session)
            return nil
        }
        cancelSwitch(in: session)
        session.pendingProviderPick = .init(pick: pick, binding: binding) { [weak self] session in
            self?.applyWaitingPick(session, overrides: overrides, admission: admission)
        }
        owner.presentation.bindingChanged(session)
        return applyWaitingPick(session, overrides: overrides, admission: admission)
    }

    /// The person chose the current provider again. Another model or setting is an ordinary change, made here because
    /// the messages that waited go on next.
    func withdrawPick(
        for pick: AgentProviderPick, tabID: UUID, binding: AgentSessionRestorationBindingToken?, appliesSettings: Bool,
        overrides: SwitchOverrides = .init(), admission: AgentSessionRuntimeHost.W25QueueAdmission? = nil
    ) {
        guard let owner = scope, let session = owner.sessions[tabID], session.currentRestorationBindingToken == binding else { return }
        guard session.selectedAgent == pick.agent else {
            // The switch was made before this arrived, so going back is a switch too.
            _ = applyPick(pick, tabID: tabID, binding: binding, overrides: overrides, admission: admission)
            return
        }
        guard switchHoldsComposer(of: session) || session.pendingProviderPick != nil else { return }
        cancelSwitch(in: session)
        session.withdrawProviderPick()
        if appliesSettings { owner.executableHost?.w25ApplyPickedSettings(pick, to: session) }
        owner.presentation.bindingChanged(session)
    }

    /// The last step of a turn's end. Nothing that it woke has run yet, so the switch or the held message goes first.
    func turnSettled(_ session: AgentTabSession, state: AgentSessionRunState) {
        guard let waiting = session.pendingProviderPick, !session.runState.isActive else { return }
        if state != .completed { scope?.executableHost?.w25ReturnQueuedMessages(in: session) }
        if !session.isComposerSubmissionInFlight { waiting.apply(session) }
    }

    /// What this chat's picker shows until the new provider is selected.
    func shownPick(for session: AgentTabSession) -> AgentShownProviderPick? {
        if let pick = session.pendingProviderPick?.pick {
            return .init(agent: pick.agent, modelRaw: pick.modelRaw, waitsForTurn: isBusy(session))
        }
        guard let mutation = providerSwitchMutation, mutation.sessionObjectID == ObjectIdentifier(session),
              mutation.phase == .preparing || mutation.phase == .detached else { return nil }
        return .init(agent: mutation.pick.agent, modelRaw: mutation.pick.modelRaw, waitsForTurn: false)
    }

    private enum PickReadiness: Equatable { case ready, wait, refused(String) }

    /// This chat alone: something still goes on in it, and its end is announced. A parked compaction note only waits for
    /// the next message, which the pick would hold.
    private func isBusy(_ session: AgentTabSession) -> Bool {
        session.runState.isActive || session.terminalCommitInProgress || session.isComposerSubmissionInFlight
            || session.mcpFollowUpRunPending || (session.selfCompactState.active != nil && !hasParkedNote(session))
            || session.pendingSelfWorktreeRelocation != nil || session.bindingTransitionInProgress || session.isChangingExecutionLocation
            || (session.isPreparingInitialWorktree && session.pendingHandoff.executionLocationFailure == nil)
    }

    private func hasParkedNote(_ session: AgentTabSession) -> Bool {
        session.selfCompactState.active?.phase == .parked
    }

    /// Waits only for work whose end is announced, so a pick can't be forgotten. Anything else refuses it.
    private func pickReadiness(_ session: AgentTabSession) -> PickReadiness {
        let provider = session.selectedAgent.displayName
        if hasParkedNote(session) { return .refused(ProviderSwitchAdmission.BusyCause.parkedNote.message(provider: provider)) }
        guard let host = scope?.executableHost, session.codexComputerUseArmingRequestID == nil,
              host.computerUseAllowsProviderDetach(session) else { return .refused(Self.reasonForPerson("computer_use_armed")) }
        if isBusy(session) || providerSwitchMutation != nil { return .wait }
        switch switchAdmission(session, ownsClaim: false, isPick: true) {
        // The switch itself waits for the last turn's cleanup, with a deadline.
        case .clear, .busy(.finishingTurn): return .ready
        case let .hard(reason): return .refused(Self.reasonForPerson(reason))
        case let .busy(cause):
            // Only a turn takes work queued without the composer, and none is coming.
            let isStuck = cause == .sessionTransfer
                || cause == .workInFlight && session.pendingInstructions.contains { $0.queuedTurn == nil }
            return isStuck ? .refused(cause.message(provider: provider)) : .wait
        }
    }

    /// Takes the pick and the composer in one step. Every later check can call this again.
    @discardableResult
    private func applyWaitingPick(
        _ session: AgentTabSession, overrides: SwitchOverrides, admission: AgentSessionRuntimeHost.W25QueueAdmission?
    ) -> Task<Void, Never>? {
        guard let owner = scope, owner.sessions[session.tabID] === session, !owner.isRetiring,
              let waiting = session.pendingProviderPick, !isBusy(session) else { return nil }
        // A parked wake waits for an empty queue, and the queue waits for this pick.
        if providerSwitchMutation == nil { owner.linkExecution?.agentSessionLinkYieldParkedWake(session) }
        guard pickReadiness(session) != .wait else { return nil }
        session.pendingProviderPick = nil
        var isSwitching = false
        // A switch checks the update again when it ends. Without one, nothing else would.
        defer { if !isSwitching { owner.linkExecution?.agentSessionLinkDrainAutoWakeReevaluationIfOwed(session: session) } }
        // Another chat has this tab now, and its queue is its own.
        guard waiting.binding == session.currentRestorationBindingToken else { return nil }
        guard let pick = waiting.pick, let command = try? owner.admit(session: session) else {
            owner.executableHost?.w25StartQueuedMessages(in: session, admission: admission)
            return nil
        }
        if pick.agent == session.selectedAgent, session.pendingHandoff.providerSwitchDelivery == nil {
            // The provider has its thread by now, so this is an ordinary change.
            owner.executableHost?.w25ApplyPickedSettings(pick, to: session)
            owner.presentation.bindingChanged(session)
            owner.executableHost?.w25StartQueuedMessages(in: session, admission: admission)
            return nil
        }
        let recheck: @AgentSessionActor () -> AgentSessionLinkModelOutcome? = {
            guard command.isCurrent, session.currentRestorationBindingToken == waiting.binding else { return .blocked(.endpointInvalidated) }
            return pick.agent.switchedOffMessage.map { .switchRefused(code: Self.switchBlockedCode, detail: $0) }
        }
        switch startSwitch(to: pick, origin: .user, command: command, recheck: recheck) {
        case let .refused(outcome):
            explain(outcome, of: pick, in: session)
            owner.executableHost?.w25StartQueuedMessages(in: session, admission: admission)
            return nil
        case let .started(claim, mutation, source):
            isSwitching = true
            return Task {
                _ = await runSwitch(
                    to: pick, origin: .user, command: command, claim: claim, mutation: mutation, source: source,
                    overrides: overrides, admission: admission, recheck: recheck, reauthorize: { .committed }
                )
            }
        }
    }

    private func explain(_ outcome: AgentSessionLinkModelOutcome, of pick: AgentProviderPick, in session: AgentTabSession) {
        switch outcome {
        case let .accepted(receipt):
            guard receipt.providerSwitch?.isSaved == false else { return }
            appendSwitchFailure("The switch to \(pick.agent.displayName) may not have been saved.", to: session)
        // Nobody can revoke a person's pick, so the chat itself is what changed.
        case .blocked: explain("The chat is busy or has changed. Try again.", of: pick, in: session)
        case let .invalid(detail), let .refused(_, detail, _), let .switchRefused(_, detail, _): explain(detail, of: pick, in: session)
        }
    }

    private func explain(_ reason: String, of pick: AgentProviderPick, in session: AgentTabSession) {
        appendSwitchFailure("Couldn't switch to \(pick.agent.displayName). \(reason)", to: session)
    }

    /// Managers read the codes. A person reads what to do.
    private static func reasonForPerson(_ reason: String) -> String {
        switch reason {
        case "computer_use_armed": "Turn off Computer Use first."
        case "pending_self_compact":
            "The last compaction may not have finished. Send a message and wait for the reply first."
        case AgentSessionLinkSendFailure.targetNotIdle.message, AgentSessionLinkSendFailure.targetLoading.message,
             AgentSessionLinkSendFailure.targetBusy.message, AgentSessionLinkSendFailure.endpointInvalidated.message,
             "changing_execution_location":
            "The chat is busy or has changed. Try again."
        default: reason
        }
    }

    /// The cause in the error's own words. A person gets a short reason in the chat instead.
    static func logSwitchFailure(_ cause: String) {
        switchLogger.error("Provider switch failed: \(cause, privacy: .private)")
    }

    private static let switchLogger = Logger(subsystem: "com.repoprompt.agents", category: "ProviderSwitch")

    private func appendSwitchFailure(_ text: String, to session: AgentTabSession) {
        session.appendItem(.system(
            text, sequenceIndex: session.nextSequenceIndex,
            recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "failed", text: text)
        ))
        session.isDirty = true
        scope?.presentation.bindingChanged(session)
        scope?.persistence.scheduleSave(for: session)
    }

    /// `recheck` is the caller's synchronous authority and catalog check; nil means still valid.
    func switchProvider(
        to pick: AgentProviderPick, origin: SwitchOrigin,
        command: AgentSessionRuntimeStore.Command, overrides: SwitchOverrides = .init(),
        recheck: @escaping @AgentSessionActor () -> AgentSessionLinkModelOutcome?,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        switch startSwitch(to: pick, origin: origin, command: command, recheck: recheck) {
        case let .refused(outcome): outcome
        case let .started(claim, mutation, source):
            await runSwitch(
                to: pick, origin: origin, command: command, claim: claim, mutation: mutation, source: source,
                overrides: overrides, admission: nil, recheck: recheck, reauthorize: reauthorize
            )
        }
    }

    private enum SwitchStart {
        case refused(AgentSessionLinkModelOutcome)
        case started(AgentSessionComposerSubmitClaim, ProviderSwitchMutation, SwitchSource)
    }

    /// Takes the composer in one step. `runSwitch` must follow, because it releases the composer.
    private func startSwitch(
        to pick: AgentProviderPick, origin: SwitchOrigin, command: AgentSessionRuntimeStore.Command,
        recheck: @AgentSessionActor () -> AgentSessionLinkModelOutcome?
    ) -> SwitchStart {
        let session = command.writer.session
        let owner = command.writer.scope
        guard owner === scope, owner.linkExecution != nil else { return .refused(.blocked(.endpointHost)) }
        if let refusal = recheck() ?? switchRefusal(session, to: pick.agent, origin: origin, ownsClaim: false) { return .refused(refusal) }
        if providerSwitchMutation != nil {
            return .refused(notIdle(
                session, ownsClaim: false, retryable: true,
                detail: "Nothing changed. Another session is switching provider. Retry once it finishes."
            ))
        }
        guard let target = owner.submissions.programmaticTarget(command),
              case let .claimed(claim) = owner.submissions.claim(
                  .init(
                      id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: session.draftText,
                      draftOrigin: .providerSwitch
                  ),
                  command: command, allowsPendingStartWithdrawal: false
              ) else { return .refused(.blocked(.targetNotIdle)) }
        guard let mutation = beginProviderSwitchMutation(command: command, pick: pick, attemptID: claim.attempt.id) else {
            owner.submissions.release(claim)
            return .refused(.blocked(.endpointInvalidated))
        }
        // Return joins the queue from here on.
        owner.presentation.bindingChanged(session)
        return .started(claim, mutation, SwitchSource(session))
    }

    private func runSwitch(
        to pick: AgentProviderPick, origin: SwitchOrigin, command: AgentSessionRuntimeStore.Command,
        claim: AgentSessionComposerSubmitClaim, mutation: ProviderSwitchMutation, source: SwitchSource,
        overrides: SwitchOverrides, admission: AgentSessionRuntimeHost.W25QueueAdmission?,
        recheck: @escaping @AgentSessionActor () -> AgentSessionLinkModelOutcome?,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        let session = command.writer.session
        let owner = command.writer.scope
        /// Nothing here may suspend: the messages that waited must be started or returned before anything else can start.
        func finish(_ outcome: AgentSessionLinkModelOutcome) -> AgentSessionLinkModelOutcome {
            // A choice or a message made before now still counts.
            owner.executableHost?.w25DrainPendingDraftOps()
            var isSaved: Bool?
            if case let .accepted(receipt) = outcome { isSaved = receipt.providerSwitch?.isSaved }
            // The person who stopped or replaced a switch needs no reason.
            let isWanted = isSaved != nil || providerSwitchMutation?.phase != .cancelled
                && session.stopState.cancellationGeneration == source.cancellationGeneration
            if origin == .user, isWanted, command.isCurrent, session.currentRestorationBindingToken == mutation.binding {
                explain(outcome, of: pick, in: session)
            }
            endProviderSwitchMutation(mutation.id)
            owner.submissions.release(claim)
            if isSaved == false { owner.executableHost?.w25ReturnQueuedMessages(in: session) }
            if let newer = session.pendingProviderPick {
                newer.apply(session)
            } else {
                owner.executableHost?.w25StartQueuedMessages(in: session, admission: admission)
            }
            // The picker goes back to the provider that is selected.
            if command.isCurrent { owner.presentation.bindingChanged(session) }
            return outcome
        }

        func parameters() -> ProviderSwitchDestination.ParameterChange? {
            pick.cursorParameter?.applying(to: session.acpModelParameterSelections, model: pick.modelRaw)
        }
        func refusal() -> AgentSessionLinkModelOutcome? {
            if let refusal = recheck() ?? switchRefusal(session, to: pick.agent, origin: origin, ownsClaim: true) { return refusal }
            guard source == SwitchSource(session), owner.submissions.isCurrent(claim), providerSwitchMutation?.phase != .cancelled
            else { return .blocked(.targetNotIdle) }
            // The model list can change while the switch waits.
            return pick.cursorParameter == nil || parameters() != nil ? nil
                : .switchRefused(code: Self.switchBlockedCode, detail: "That model no longer offers this setting.")
        }
        /// Checked after each suspension before detach, so a cancelled or superseded switch is not
        /// reported as whatever error its interrupted step returned.
        func interruption() -> AgentSessionLinkModelOutcome? {
            Task.isCancelled ? .blocked(.endpointInvalidated) : refusal()
        }
        guard let links = owner.linkExecution else { return finish(.blocked(.endpointHost)) }
        let sourceName = "\(session.selectedAgent.displayName) / \(links.commands.modelDisplayName(session))"
        if let teardown = owner.execution?.captureTerminalTeardown(for: session), !teardown.ownerships.isEmpty {
            _ = await Self.awaitProviderSwitchDeadline { await teardown.waitForCompletion()
                return true
            }
            if let interruption = interruption() { return finish(interruption) }
        }
        let isIdle = await Self.awaitProviderSwitchDeadline(expiry: overrides.idleExpiry) {
            do {
                if let probe = overrides.idleProbe { try await probe(session) } else {
                    try await AgentSessionWorktreeRuntime.requireIdleProvider(session)
                }
            } catch { return false }
            return true
        } ?? false
        if let interruption = interruption() { return finish(interruption) }
        // The session already reads as sendable here, so waiting for that would return at once.
        guard isIdle else {
            return finish(.switchRefused(
                code: Self.switchBlockedCode,
                detail: origin == .user
                    ? ProviderSwitchAdmission.BusyCause.finishingTurn.message(provider: session.selectedAgent.displayName)
                    : "The current provider has not confirmed it is idle. Nothing changed. Read the session before trying again."
            ))
        }
        let authorization = await reauthorize()
        guard authorization == .committed else { return finish(.blocked(authorization.refusal)) }
        if let interruption = interruption() { return finish(interruption) }
        let rollback = ProviderSwitchRollback(session)
        guard let retire = detachProviderForSwitch(
            claim: claim, mutationID: mutation.id, retirementOverride: overrides.retirement
        ) else {
            return finish(.blocked(.endpointInvalidated))
        }
        // The old provider is gone now. Cancelling the caller must not abandon the rest.
        return await owner.retainMessageEffect(for: session) { [self] in
            defer { owner.mcp.handleObservedMCPStateChange(for: session) }
            _ = await Self.awaitProviderSwitchDeadline { await retire()
                return true
            }
            // Built once the old provider has stopped, so nothing it wrote last is left out.
            let handover: Handover?
            await overrides.beforeHandover?()
            do { handover = try await self.handover(session, to: pick.agent, links: links) } catch {
                Self.logSwitchFailure("\(error)")
                return finish(.switchRefused(
                    code: Self.switchBlockedCode,
                    detail: origin == .user ? "The conversation couldn't be prepared. Try again."
                        : "The handover could not be prepared. \(error.localizedDescription)"
                ))
            }
            // Stopping the old provider and building the handover can take long enough for the grant to be
            // revoked. Nothing may suspend between these checks and the commit. A refusal keeps the saved
            // thread IDs, so the next turn resumes the original thread.
            let authorization = await reauthorize()
            guard authorization == .committed else { return finish(.blocked(authorization.refusal)) }
            owner.executableHost?.w25DrainPendingDraftOps()
            if let refusal = refusal() { return finish(refusal) }
            let destinationName = AgentModelCatalog.displayName(
                for: pick.modelRaw, agentKind: pick.agent,
                availability: links.commands.modelAvailability() ?? .none, includeEffortSuffix: false
            )
            let result = await commitProviderSwitch(
                .init(
                    agent: pick.agent, model: pick.modelRaw, payload: handover?.payload,
                    cutoff: handover?.cutoff, parameters: parameters(), reasoningEffortRaw: pick.reasoningEffortRaw
                ),
                claim: claim, mutationID: mutation.id, rollback: rollback,
                message: "Provider changed from \(sourceName) to \(pick.agent.displayName) / \(destinationName).",
                beforeSave: overrides.beforeSave
            )
            return finish(Self.switchOutcome(result, pick: pick, origin: origin, handover: handover))
        }.value
    }

    private static func switchOutcome(
        _ result: ProviderSwitchCommitResult, pick: AgentProviderPick, origin: SwitchOrigin, handover: Handover?
    ) -> AgentSessionLinkModelOutcome {
        let isSaved: Bool
        switch result {
        case .refused: return .blocked(.endpointInvalidated)
        case let .rolledBack(message):
            return .switchRefused(
                code: AgentSessionLinkSendFailure.persistenceFailed.rawValue,
                detail: origin == .user ? "The change couldn't be saved. Try again."
                    : "The switch could not be saved, so the original provider and thread were restored. \(message)"
            )
        case .saved: isSaved = true
        case .unconfirmed: isSaved = false
        }
        return .accepted(.init(
            // AgentModelSelectionID traps on an empty model, which is the default of a provider with no models loaded.
            modelID: "\(pick.agent.rawValue):\(pick.modelRaw)",
            modelRaw: pick.modelRaw, reasoningEffortRaw: pick.reasoningEffortRaw, changed: true,
            providerSwitch: .init(handover: AgentProviderHandover.displayMode(in: handover?.payload)?.rawValue, isSaved: isSaved)
        ))
    }

    // MARK: - Admission

    static let switchBlockedCode = "provider_switch_blocked"

    /// Offer only automatic switches that pass the same transition and permission gates.
    /// The actual handoff still rechecks both, including after provider retirement.
    func automaticSwitchDestinations(for session: AgentTabSession, among agents: [AgentProviderKind]) -> [AgentProviderKind] {
        guard !agents.isEmpty, providerSwitchMutation == nil, session.codexComputerUseArmingRequestID == nil,
              let host = scope?.executableHost,
              case .clear = switchAdmission(session, ownsClaim: false) else { return [] }
        return agents.filter { accessRefusal(session, to: $0, host: host) == nil }
    }

    /// An unconfirmed handover does not block a switch. It stays unconfirmed for the new provider.
    /// The composer messages in the queue wait for a pick, and for any switch that is already running.
    private func switchAdmission(_ session: AgentTabSession, ownsClaim: Bool, isPick: Bool = false) -> ProviderSwitchAdmission {
        let isUnconfirmed = AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session)
        let held = ownsClaim || isPick ? Set(session.pendingInstructions.compactMap { $0.queuedTurn?.id }) : []
        return providerSwitchTransitionAdmission(
            session, ownsComposerClaim: ownsClaim, resolvingHandoff: isUnconfirmed ? session.pendingHandoff : nil, holding: held
        )
    }

    private func switchRefusal(
        _ session: AgentTabSession, to agent: AgentProviderKind, origin: SwitchOrigin, ownsClaim: Bool
    ) -> AgentSessionLinkModelOutcome? {
        guard session.codexComputerUseArmingRequestID == nil else { return .blocked(.targetNotIdle) }
        switch switchAdmission(session, ownsClaim: ownsClaim, isPick: origin == .user) {
        case .clear: break
        case .busy(.finishingTurn) where origin == .user && !ownsClaim: break // It waits for this first.
        case let .busy(cause):
            let reason = cause.message(provider: session.selectedAgent.displayName)
            return origin == .user ? .switchRefused(code: Self.switchBlockedCode, detail: reason)
                : notIdle(session, ownsClaim: ownsClaim, detail: "Nothing changed. Blocked by: \(reason)")
        case let .hard(reason):
            return .switchRefused(
                code: Self.switchBlockedCode,
                detail: origin == .user ? Self.reasonForPerson(reason) : "Nothing changed. Blocked by: \(reason)"
            )
        }
        guard let host = scope?.executableHost else { return .blocked(.endpointHost) }
        return origin == .user ? nil : accessRefusal(session, to: agent, host: host)
    }

    private func accessRefusal(
        _ session: AgentTabSession, to agent: AgentProviderKind, host: AgentSessionRuntimeHost
    ) -> AgentSessionLinkModelOutcome? {
        let bindings = host.providerBindingService
        func subagentProfile(_ agent: AgentProviderKind) -> AgentProviderPermissionProfile {
            bindings.permissionProfileForMCPActivation(isSubagent: true, provider: agent.providerBindingID)
        }
        var policies = [(session.permissionProfile, host.permissionProfile(for: session, switchingTo: agent))]
        if !AgentSessionMCPRuntime.isMCPResidentAppOwned(session) {
            // MCP control can end, or resume on a later steer, and swap which policy applies. Neither
            // moment asks again, so the switch must be safe under both.
            policies += [(.userConfigured, .userConfigured), (subagentProfile(session.selectedAgent), subagentProfile(agent))]
        }
        for (source, destination) in policies {
            let current = bindings.preferences.effectivePermissionLevel(for: session.selectedAgent, profile: source)
            let next = bindings.preferences.effectivePermissionLevel(for: agent, profile: destination)
            // Only these two boundaries mean the same thing for every provider: Full Access, and
            // Codex's read-only sandbox, which no other provider offers.
            guard next.isWarning && !current.isWarning || current == .codex(.readOnly) else { continue }
            return .switchRefused(
                code: Self.switchBlockedCode,
                detail: "\(agent.displayName) is set to \(next.displayName)\(destination == .userConfigured ? "" : " for sub-agents"), "
                    + "which would widen this session's \(current.displayName) access. Only the user can switch it in RepoPrompt."
            )
        }
        return nil
    }

    /// `target_not_idle` advises waiting until the session is sendable. When it already is, that
    /// returns at once and the caller loops, so report the block itself instead.
    private func notIdle(
        _ session: AgentTabSession, ownsClaim: Bool, retryable: Bool = false, detail: String
    ) -> AgentSessionLinkModelOutcome {
        let readiness = AgentSessionLinkDeliveryReadiness.evaluate(
            snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                session: session, endpointMatchesGrant: true, isClosing: false, ignoresComposerSubmissionInFlight: ownsClaim
            )
        )
        guard readiness == .ready else { return .blocked(.targetNotIdle) }
        return .switchRefused(code: Self.switchBlockedCode, detail: detail, retryable: retryable)
    }

    /// Everything whose change while suspended would make the rollback stale.
    private struct SwitchSource: Equatable {
        let agent: AgentProviderKind
        let model: String
        let effort: String?
        let claudeEffort: String?
        let parameters: [ACPModelParameterSelection]
        let handoff: AgentPendingHandoffState
        let cancellationGeneration: UUID
        let permissionProfile: AgentProviderPermissionProfile
        let controlGeneration: UInt64
        let controlActivationID: UUID?

        @AgentSessionActor
        init(_ session: AgentTabSession) {
            agent = session.selectedAgent
            model = session.selectedModelRaw
            effort = session.selectedReasoningEffortRaw
            claudeEffort = session.selectedClaudeEffortRaw
            parameters = session.acpModelParameterSelections
            handoff = session.pendingHandoff
            cancellationGeneration = session.stopState.cancellationGeneration
            permissionProfile = session.permissionProfile
            controlGeneration = session.mcpControlActivationGeneration
            controlActivationID = session.mcpControlContext?.activationID
        }
    }

    // MARK: - Handover

    private typealias Handover = (payload: String, cutoff: UUID?)

    /// Only names the history. The next send adds the turns that fit beside its message, so size cannot stop a switch.
    private func handover(
        _ session: AgentTabSession, to agent: AgentProviderKind, links: AgentSessionLinkExecutionRuntime
    ) async throws -> Handover? {
        let slot = session.pendingHandoff
        // Nothing was sent since the last switch, so its handover still says what no provider has seen.
        if slot.providerSwitchDelivery != nil, let payload = slot.payload, ProviderSwitchCarrierDescriptor(payload) != nil {
            return (payload, slot.sourceItemID)
        }
        // Without usable saved text, everything up to the last message is history for the new provider.
        let source = try AgentProviderHandover.Source(
            provider: session.selectedAgent.displayName, model: links.commands.modelDisplayName(session)
        )
        let reference = links.providerSwitchHistoryReference(session, destination: agent)
        let (transcript, items, nextSequence, state) = (session.transcript, session.items, session.nextSequenceIndex, session.runState)
        return try await Task.detached(priority: .userInitiated) {
            let (projection, cutoff) = try Self.providerSwitchProjection(
                transcript: transcript, items: items, nextSequence: nextSequence, state: state, originalSlot: slot, stale: true
            )
            return AgentProviderHandover.reference(to: projection, source: source, historyReference: reference).map { ($0, cutoff) }
        }.value
    }
}
