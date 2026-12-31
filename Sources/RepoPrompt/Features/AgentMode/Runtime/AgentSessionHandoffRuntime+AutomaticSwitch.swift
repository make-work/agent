import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// The one provider switch, for a person, an agent and Agents Map. It never stops a run and sends nothing.
extension AgentSessionHandoffRuntime {
    /// An agent may not widen its access by switching. A person may.
    enum SwitchOrigin { case user, agent }

    enum PickResult { case settled, notReady }

    /// Replacements for provider work that tests cannot run.
    struct SwitchOverrides {
        var idleProbe: (@AgentSessionActor (AgentTabSession) async throws -> Void)?
        var retirement: (@AgentSessionActor (AgentTabSession) async -> Void)?
        var beforeHandover: (@AgentSessionActor () async -> Void)?
        var beforeSave: (@AgentSessionActor (AgentTabSession) -> Void)?
    }

    /// A person's choice in the picker. A failed switch explains itself in the chat it was made in.
    func applyPick(
        _ pick: AgentProviderPick, tabID: UUID, binding: AgentSessionRestorationBindingToken?, overrides: SwitchOverrides = .init()
    ) async -> PickResult {
        guard let owner = scope, let session = owner.sessions[tabID], session.currentRestorationBindingToken == binding,
              let command = try? owner.admit(session: session) else { return .settled }
        guard switchAdmission(session, ownsClaim: false) == .clear else { return .notReady }
        let outcome = await switchProvider(
            to: pick, origin: .user, command: command, overrides: overrides,
            recheck: {
                guard command.isCurrent, session.currentRestorationBindingToken == binding else { return .blocked(.endpointInvalidated) }
                return pick.agent.switchedOffMessage.map { .switchRefused(code: Self.switchBlockedCode, detail: $0) }
            },
            reauthorize: { .committed }
        )
        let text: String
        switch outcome {
        case let .accepted(receipt):
            guard receipt.providerSwitch?.isSaved == false else { return .settled }
            text = "The switch to \(pick.agent.displayName) may not have been saved."
        case let .blocked(failure): text = "Couldn't switch to \(pick.agent.displayName). \(failure.message)"
        case let .invalid(detail), let .refused(_, detail, _), let .switchRefused(_, detail, _):
            text = "Couldn't switch to \(pick.agent.displayName). \(detail)"
        }
        guard command.isCurrent, session.currentRestorationBindingToken == binding else { return .settled }
        session.appendItem(.system(
            text, sequenceIndex: session.nextSequenceIndex,
            recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "failed", text: text)
        ))
        session.isDirty = true
        owner.presentation.bindingChanged(session)
        owner.persistence.scheduleSave(for: session)
        return .settled
    }

    /// `recheck` is the caller's synchronous authority and catalog check; nil means still valid.
    func switchProvider(
        to pick: AgentProviderPick, origin: SwitchOrigin,
        command: AgentSessionRuntimeStore.Command, overrides: SwitchOverrides = .init(),
        recheck: @escaping @AgentSessionActor () -> AgentSessionLinkModelOutcome?,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        let session = command.writer.session
        let owner = command.writer.scope
        guard owner === scope, let links = owner.linkExecution else { return .blocked(.endpointHost) }
        if let refusal = recheck() ?? switchRefusal(session, to: pick.agent, origin: origin, ownsClaim: false) { return refusal }
        if providerSwitchMutation != nil {
            return notIdle(
                session, ownsClaim: false, retryable: true,
                detail: "Nothing changed. Another session is switching provider. Retry once it finishes."
            )
        }
        guard let target = owner.submissions.programmaticTarget(command),
              case let .claimed(claim) = owner.submissions.claim(
                  .init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: session.draftText),
                  command: command, allowsPendingStartWithdrawal: false
              ) else { return .blocked(.targetNotIdle) }
        guard let mutation = beginProviderSwitchMutation(command: command, previewID: claim.attempt.id) else {
            owner.submissions.release(claim)
            return .blocked(.endpointInvalidated)
        }
        func finish(_ outcome: AgentSessionLinkModelOutcome) -> AgentSessionLinkModelOutcome {
            endProviderSwitchMutation(mutation.id)
            owner.submissions.release(claim)
            return outcome
        }

        let source = SwitchSource(session)
        func parameters() -> ProviderSwitchDestination.ParameterChange? {
            pick.cursorParameter?.applying(to: session.acpModelParameterSelections, model: pick.modelRaw)
        }
        func refusal() -> AgentSessionLinkModelOutcome? {
            if let refusal = recheck() ?? switchRefusal(session, to: pick.agent, origin: origin, ownsClaim: true) { return refusal }
            guard source == SwitchSource(session), owner.submissions.isCurrent(claim) else { return .blocked(.targetNotIdle) }
            // The model list can change while the switch waits.
            return pick.cursorParameter == nil || parameters() != nil ? nil
                : .switchRefused(code: Self.switchBlockedCode, detail: "That model no longer offers this setting.")
        }
        /// Checked after each suspension before detach, so a cancelled or superseded switch is not
        /// reported as whatever error its interrupted step returned.
        func interruption() -> AgentSessionLinkModelOutcome? {
            Task.isCancelled ? .blocked(.endpointInvalidated) : refusal()
        }
        let sourceName = "\(session.selectedAgent.displayName) / \(links.commands.modelDisplayName(session))"
        let isIdle = await Self.awaitProviderSwitchDeadline {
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
                detail: "The current provider has not confirmed it is idle. Nothing changed."
                    + (origin == .agent ? " Read the session before trying again." : "")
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
                return finish(.switchRefused(
                    code: Self.switchBlockedCode, detail: "The handover could not be prepared. \(error.localizedDescription)"
                ))
            }
            // Stopping the old provider and building the handover can take long enough for the grant to be
            // revoked. Nothing may suspend between these checks and the commit. A refusal keeps the saved
            // thread IDs, so the next turn resumes the original thread.
            let authorization = await reauthorize()
            guard authorization == .committed else { return finish(.blocked(authorization.refusal)) }
            if let refusal = refusal() { return finish(refusal) }
            let destinationName = AgentModelCatalog.displayName(
                for: pick.modelRaw, agentKind: pick.agent,
                availability: links.commands.modelAvailability() ?? .none, includeEffortSuffix: false
            )
            let result = await commitProviderSwitch(
                .replace(.init(
                    agent: pick.agent, model: pick.modelRaw, payload: handover?.payload,
                    cutoff: handover?.cutoff, parameters: parameters(), reasoningEffortRaw: pick.reasoningEffortRaw
                )),
                claim: claim, mutationID: mutation.id, rollback: rollback,
                message: "Provider changed from \(sourceName) to \(pick.agent.displayName) / \(destinationName).",
                // The result reports it to the caller; the transcript needs no second error row.
                presentFailure: { _ in true }, beforeSave: overrides.beforeSave
            )
            return finish(Self.switchOutcome(result, pick: pick, handover: handover))
        }.value
    }

    private static func switchOutcome(
        _ result: ProviderSwitchCommitResult, pick: AgentProviderPick, handover: Handover?
    ) -> AgentSessionLinkModelOutcome {
        let isSaved: Bool
        switch result {
        case .refused: return .blocked(.endpointInvalidated)
        case let .rolledBack(message):
            return .switchRefused(
                code: AgentSessionLinkSendFailure.persistenceFailed.rawValue,
                detail: "The switch could not be saved, so the original provider and thread were restored. \(message)"
            )
        case .saved: isSaved = true
        case .unconfirmed: isSaved = false
        }
        return .accepted(.init(
            modelID: AgentModelSelectionID(agentRaw: pick.agent.rawValue, modelRaw: pick.modelRaw).rawValue,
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
    private func switchAdmission(_ session: AgentTabSession, ownsClaim: Bool) -> ProviderSwitchAdmission {
        let isUnconfirmed = AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session)
        return providerSwitchTransitionAdmission(
            session, ownsComposerClaim: ownsClaim, resolvingHandoff: isUnconfirmed ? session.pendingHandoff : nil
        )
    }

    private func switchRefusal(
        _ session: AgentTabSession, to agent: AgentProviderKind, origin: SwitchOrigin, ownsClaim: Bool
    ) -> AgentSessionLinkModelOutcome? {
        guard session.codexComputerUseArmingRequestID == nil else { return .blocked(.targetNotIdle) }
        switch switchAdmission(session, ownsClaim: ownsClaim) {
        case .clear: break
        case let .forceable(cause):
            return notIdle(
                session, ownsClaim: ownsClaim,
                detail: "Nothing changed. Blocked by: \(cause.message(provider: session.selectedAgent.displayName))"
            )
        case let .hard(message): return .switchRefused(code: Self.switchBlockedCode, detail: "Nothing changed. Blocked by: \(message)")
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
