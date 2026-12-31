import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Provider switch without a person choosing the handover. It drives the same mutation, detach and
/// commit as the reviewed switch, never stops a run, and sends nothing.
extension AgentSessionHandoffRuntime {
    /// `recheck` is the caller's synchronous authority and catalog check; nil means still valid.
    func switchProviderAutomatically(
        to selection: AgentModelCatalogRuntime.Selection,
        command: AgentSessionRuntimeStore.Command,
        recheck: @escaping @AgentSessionActor () -> AgentSessionLinkModelOutcome?,
        reauthorize: @escaping @AgentSessionActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        let session = command.writer.session
        let owner = command.writer.scope
        guard owner === scope, let links = owner.linkExecution else { return .blocked(.endpointHost) }
        if let refusal = recheck() ?? switchRefusal(session, to: selection.agent, ownsClaim: false) { return refusal }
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
        func refusal() -> AgentSessionLinkModelOutcome? {
            recheck() ?? switchRefusal(session, to: selection.agent, ownsClaim: true)
                ?? (source == SwitchSource(session) && owner.submissions.isCurrent(claim) ? nil : .blocked(.targetNotIdle))
        }
        /// Checked after each suspension before detach, so a cancelled or superseded switch is not
        /// reported as whatever error its interrupted step returned.
        func interruption() -> AgentSessionLinkModelOutcome? {
            Task.isCancelled ? .blocked(.endpointInvalidated) : refusal()
        }
        let sourceName = "\(session.selectedAgent.displayName) / \(links.commands.modelDisplayName(session))"
        let prepared = await automaticHandover(to: selection, command: command, links: links)
        if let interruption = interruption() { return finish(interruption) }
        let handover: AutomaticHandover
        switch prepared {
        case let .success(value): handover = value
        case let .failure(failure): return finish(.switchRefused(code: failure.code, detail: failure.detail))
        }
        let isIdle = await Self.awaitProviderSwitchDeadline {
            do { try await AgentSessionWorktreeRuntime.requireIdleProvider(session) } catch { return false }
            return true
        } ?? false
        if let interruption = interruption() { return finish(interruption) }
        // The session already reads as sendable here, so waiting for that would return at once.
        guard isIdle else {
            return finish(.switchRefused(
                code: Self.switchBlockedCode,
                detail: "The current provider has not confirmed it is idle. Nothing changed. Read the session before trying again."
            ))
        }
        let authorization = await reauthorize()
        guard authorization == .committed else { return finish(.blocked(authorization.refusal)) }
        if let interruption = interruption() { return finish(interruption) }
        let rollback = ProviderSwitchRollback(session)
        guard let retire = detachProviderForSwitch(claim: claim, mutationID: mutation.id, retirementOverride: nil) else {
            return finish(.blocked(.endpointInvalidated))
        }
        // The old provider is gone now. Cancelling the caller must not abandon the rest.
        return await owner.retainMessageEffect(for: session) { [self] in
            defer { owner.mcp.handleObservedMCPStateChange(for: session) }
            _ = await Self.awaitProviderSwitchDeadline { await retire()
                return true
            }
            // Retirement can take long enough for the grant to be revoked. A refusal here keeps the
            // saved thread IDs, so the next turn resumes the original thread.
            let authorization = await reauthorize()
            guard authorization == .committed else { return finish(.blocked(authorization.refusal)) }
            if let refusal = refusal() { return finish(refusal) }
            let destinationName = AgentModelCatalog.displayName(
                for: selection.storedModelRaw, agentKind: selection.agent,
                availability: links.commands.modelAvailability() ?? .none, includeEffortSuffix: false
            )
            let result = await commitProviderSwitch(
                .replace(.init(
                    agent: selection.agent, model: selection.storedModelRaw, payload: handover.payload,
                    cutoff: handover.cutoff, parameters: nil, reasoningEffortRaw: selection.reasoningEffortRaw
                )),
                claim: claim, mutationID: mutation.id, rollback: rollback,
                message: "Provider changed from \(sourceName) to \(selection.agent.displayName) / \(destinationName); handover: \(handover.label).",
                // The result reports it to the caller; the transcript needs no second error row.
                presentFailure: { _ in true }, beforeSave: nil
            )
            return finish(Self.switchOutcome(result, selection: selection, handover: handover))
        }.value
    }

    private static func switchOutcome(
        _ result: ProviderSwitchCommitResult, selection: AgentModelCatalogRuntime.Selection, handover: AutomaticHandover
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
            modelID: selection.id.rawValue, modelRaw: selection.storedModelRaw,
            reasoningEffortRaw: selection.reasoningEffortRaw, changed: true,
            providerSwitch: .init(handover: handover.mode?.rawValue, isSaved: isSaved)
        ))
    }

    // MARK: - Admission

    static let switchBlockedCode = "provider_switch_blocked"

    /// Offer only automatic switches that pass the same transition and permission gates.
    /// The actual handoff still rechecks both, including after provider retirement.
    func automaticSwitchDestinations(for session: AgentTabSession, among agents: [AgentProviderKind]) -> [AgentProviderKind] {
        guard !agents.isEmpty, providerSwitchMutation == nil, session.codexComputerUseArmingRequestID == nil,
              let host = scope?.executableHost,
              case .clear = providerSwitchTransitionAdmission(session) else { return [] }
        return agents.filter { accessRefusal(session, to: $0, host: host) == nil }
    }

    private func switchRefusal(
        _ session: AgentTabSession, to agent: AgentProviderKind, ownsClaim: Bool
    ) -> AgentSessionLinkModelOutcome? {
        // Only an explicit user switch may supersede an in-flight arming request.
        guard session.codexComputerUseArmingRequestID == nil else { return .blocked(.targetNotIdle) }
        switch providerSwitchTransitionAdmission(session, ownsComposerClaim: ownsClaim) {
        case .clear: break
        case let .forceable(cause):
            return notIdle(
                session, ownsClaim: ownsClaim,
                detail: "Nothing changed. Blocked by: \(cause.message(provider: session.selectedAgent.displayName))"
            )
        case let .hard(message): return .switchRefused(code: Self.switchBlockedCode, detail: "Nothing changed. Blocked by: \(message)")
        }
        guard let host = scope?.executableHost else { return .blocked(.endpointHost) }
        return accessRefusal(session, to: agent, host: host)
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

    /// Everything whose change while suspended would make the prepared handover or rollback stale.
    private struct SwitchSource: Equatable {
        let agent: AgentProviderKind
        let model: String
        let effort: String?
        let claudeEffort: String?
        let parameters: [ACPModelParameterSelection]
        let itemsRevision: Int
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
            itemsRevision = session.sourceItemsRevision
            handoff = session.pendingHandoff
            cancellationGeneration = session.stopState.cancellationGeneration
            permissionProfile = session.permissionProfile
            controlGeneration = session.mcpControlActivationGeneration
            controlActivationID = session.mcpControlContext?.activationID
        }
    }

    // MARK: - Handover

    private struct AutomaticHandover {
        let mode: AgentProviderHandover.Mode?
        let payload: String?
        let cutoff: UUID?

        var label: String {
            switch mode {
            case .history: "Full history"
            case .newestTurns: "Recent turns"
            case .summary: "Summary"
            case nil: "none"
            }
        }
    }

    private struct HandoverFailure: Error {
        let code: String
        let detail: String
    }

    /// Full history when it fits, else the newest complete turns. The next message is unknown, so
    /// reserve the largest one a link can deliver once escaped, inside whatever context a first message adds.
    private func automaticHandover(
        to selection: AgentModelCatalogRuntime.Selection, command: AgentSessionRuntimeStore.Command,
        links: AgentSessionLinkExecutionRuntime
    ) async -> Result<AutomaticHandover, HandoverFailure> {
        let session = command.writer.session
        let descriptor = session.pendingHandoff.payload.flatMap(ProviderSwitchCarrierDescriptor.init)
        guard let source = Self.providerSwitchSource(
            session, descriptor: descriptor, modelName: links.commands.modelDisplayName(session)
        ) else {
            let failure = AgentSessionLinkSendFailure.providerHandoverNeedsReview
            return .failure(.init(code: failure.rawValue, detail: failure.message))
        }
        do {
            let reserve = String(
                repeating: "x", // Whitespace alone would be trimmed away.
                count: AgentSessionLinkMessageEnvelope.renderedMaxBytes
            )
            let composed = try await links.commands.input.buildInitialThreadMessageIfNeeded(
                session: session, initialMessage: reserve, assumeFreshProvider: true,
                input: { try await links.commands.initialThreadInput(session, command) },
                isCurrent: { command.isCurrent && !Task.isCancelled }
            )
            let reference = links.providerSwitchHistoryReference(session, destination: selection.agent)
            let budget = links.providerSwitchPreviewBudget(
                session, destination: selection.agent, model: selection.storedModelRaw,
                instructions: links.providerSwitchInstructionStrings(session, destination: selection.agent),
                composedInput: composed
            )
            let carriers = try await Self.providerSwitchProjectedCarriers(
                transcript: session.transcript, items: session.items, nextSequence: session.nextSequenceIndex,
                state: session.runState, originalSlot: session.pendingHandoff, stale: AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session),
                source: source, reference: reference, budget: budget
            )
            guard carriers.projection.hasHistory else {
                return .success(.init(mode: nil, payload: nil, cutoff: nil))
            }
            guard let carrier = budget.fits(carriers.full) ? carriers.full : carriers.recent else {
                return .failure(.init(
                    code: AgentSessionLinkSendFailure.providerHandoverDoesNotFit.rawValue,
                    detail: "Neither the full history nor the last turn fits this model with room for a message. "
                        + "Nothing changed. Choose a model with a larger context window."
                ))
            }
            let payload = await Task.detached(priority: .userInitiated) { AgentProviderHandover.render(carrier) }.value
            return .success(.init(mode: carrier.mode, payload: payload, cutoff: carriers.cutoff))
        } catch {
            return .failure(.init(
                code: Self.switchBlockedCode, detail: "The handover could not be prepared. Nothing changed. \(error.localizedDescription)"
            ))
        }
    }
}
