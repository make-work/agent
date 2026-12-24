import Foundation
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
        recheck: @escaping @MainActor () -> AgentSessionLinkModelOutcome?,
        reauthorize: @escaping @MainActor () async -> AgentSessionLinkSendCommitOutcome
    ) async -> AgentSessionLinkModelOutcome {
        let session = command.writer.session
        let owner = command.writer.scope
        guard owner === scope, let links = owner.linkExecution else { return .blocked(.endpointHost) }
        if let refusal = recheck() ?? switchRefusal(session, to: selection.agent, ownsClaim: false) { return refusal }
        guard let target = owner.submissions.programmaticTarget(command),
              case let .claimed(claim) = owner.submissions.claim(
                  .init(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: session.draftText),
                  command: command, allowsPendingStartWithdrawal: false
              ) else { return .blocked(.targetNotIdle) }
        guard let mutation = beginProviderSwitchMutation(command: command, previewID: claim.attempt.id) else {
            owner.submissions.release(claim)
            return .blocked(.targetNotIdle)
        }
        func finish() {
            endProviderSwitchMutation(mutation.id)
            owner.submissions.release(claim)
        }

        let source = SwitchSource(session)
        func refusal() -> AgentSessionLinkModelOutcome? {
            recheck() ?? switchRefusal(session, to: selection.agent, ownsClaim: true)
                ?? (source == SwitchSource(session) && owner.submissions.isCurrent(claim) ? nil : .blocked(.targetNotIdle))
        }
        let sourceName = "\(session.selectedAgent.displayName) / \(links.commands.modelDisplayName(session))"
        let handover: AutomaticHandover
        switch await automaticHandover(to: selection, command: command, links: links) {
        case let .success(value): handover = value
        case let .failure(failure):
            finish()
            return .switchRefused(code: failure.code, detail: failure.detail)
        }
        let isIdle = await Self.awaitProviderSwitchDeadline {
            do { try await AgentSessionWorktreeRuntime.requireIdleProvider(session) } catch { return false }
            return true
        } ?? false
        // The session already reads as sendable here, so waiting for that would return at once.
        guard isIdle else {
            finish()
            return .switchRefused(
                code: Self.switchBlockedCode,
                detail: "The current provider has not confirmed it is idle. Nothing changed. Read the session before trying again."
            )
        }
        let authorization = await reauthorize()
        guard authorization == .committed, !Task.isCancelled else {
            finish()
            return .blocked(authorization == .committed ? .endpointInvalidated : authorization.refusal)
        }
        if let refusal = refusal() {
            finish()
            return refusal
        }
        let rollback = ProviderSwitchRollback(session)
        guard let retire = detachProviderForSwitch(claim: claim, mutationID: mutation.id, retirementOverride: nil) else {
            finish()
            return .blocked(.endpointInvalidated)
        }
        // The old provider is gone now. Cancelling the caller must not abandon the rest.
        return await owner.retainMessageEffect(for: session) { [self] in
            _ = await Self.awaitProviderSwitchDeadline { await retire()
                return true
            }
            // Retirement can take long enough for the grant to be revoked. A refusal here keeps the
            // saved thread IDs, so the next turn resumes the original thread.
            let authorization = await reauthorize()
            var outcome = authorization == .committed ? refusal() : .blocked(authorization.refusal)
            if outcome == nil {
                let destinationName = AgentModelCatalog.displayName(
                    for: selection.storedModelRaw, agentKind: selection.agent,
                    availability: links.commands.modelAvailability() ?? .none, includeEffortSuffix: false
                )
                var failure: String?
                let result = await commitProviderSwitch(
                    .replace(.init(
                        agent: selection.agent, model: selection.storedModelRaw, payload: handover.payload,
                        cutoff: handover.cutoff, parameters: nil, reasoningEffortRaw: selection.reasoningEffortRaw
                    )),
                    claim: claim, mutationID: mutation.id, rollback: rollback,
                    message: "Provider changed from \(sourceName) to \(selection.agent.displayName) / \(destinationName); handover: \(handover.label).",
                    // Already reported to the caller; the transcript needs no second error row.
                    presentFailure: { failure = $0
                        return true
                    }, beforeSave: nil
                )
                outcome = switchOutcome(result, selection: selection, session: session, handover: handover, failure: failure)
            }
            finish()
            owner.mcp.handleObservedMCPStateChange(for: session)
            return outcome ?? .blocked(.endpointInvalidated)
        }.value
    }

    /// A failed commit leaves the session on whichever side is true: rolled back, or on the
    /// destination because the write may have landed.
    private func switchOutcome(
        _ result: ProviderSwitchCommitResult, selection: AgentModelCatalogRuntime.Selection,
        session: AgentTabSession, handover: AutomaticHandover, failure: String?
    ) -> AgentSessionLinkModelOutcome {
        var isSaved = false
        if case .applied = result { isSaved = true }
        guard isSaved || session.selectedAgent == selection.agent else {
            return .switchRefused(
                code: AgentSessionLinkSendFailure.persistenceFailed.rawValue,
                detail: "The switch could not be saved, so the original provider and thread were restored. " + (failure ?? "")
            )
        }
        return .accepted(.init(
            modelID: selection.id.rawValue, modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedReasoningEffortRaw, changed: true,
            providerSwitch: .init(handover: handover.mode?.rawValue, isSaved: isSaved)
        ))
    }

    // MARK: - Admission

    static let switchBlockedCode = "provider_switch_blocked"

    private func switchRefusal(
        _ session: AgentTabSession, to agent: AgentProviderKind, ownsClaim: Bool
    ) -> AgentSessionLinkModelOutcome? {
        switch providerSwitchTransitionAdmission(session, ownsComposerClaim: ownsClaim) {
        case .clear: break
        case let .forceable(cause):
            // Some of these (a parked compaction note, a resume transfer) leave the session sendable,
            // so telling the caller to wait for that would return at once and loop.
            let readiness = AgentSessionLinkDeliveryReadiness.evaluate(
                snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                    session: session, endpointMatchesGrant: true, isClosing: false, ignoresComposerSubmissionInFlight: ownsClaim
                )
            )
            guard readiness == .ready else { return .blocked(.targetNotIdle) }
            return .switchRefused(
                code: Self.switchBlockedCode,
                detail: "Nothing changed. Blocked by: \(cause.message(provider: session.selectedAgent.displayName))"
            )
        case let .hard(message): return .switchRefused(code: Self.switchBlockedCode, detail: "Nothing changed. Blocked by: \(message)")
        }
        guard let host = scope?.executableHost else { return .blocked(.endpointHost) }
        let levels = host.providerBindingService.preferences
        let current = levels.effectivePermissionLevel(for: session.selectedAgent, profile: session.permissionProfile)
        let next = levels.effectivePermissionLevel(for: agent, profile: host.permissionProfile(for: session, switchingTo: agent))
        // Only these two boundaries mean the same thing for every provider: Full Access, and Codex's
        // read-only sandbox, which no other provider offers.
        guard next.isWarning && !current.isWarning || current == .codex(.readOnly) else { return nil }
        return .switchRefused(
            code: Self.switchBlockedCode,
            detail: "\(agent.displayName) is set to \(next.displayName), which would widen this session's "
                + "\(current.displayName) access. Only the user can switch it in RepoPrompt."
        )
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

        @MainActor
        init(_ session: AgentTabSession) {
            agent = session.selectedAgent
            model = session.selectedModelRaw
            effort = session.selectedReasoningEffortRaw
            claudeEffort = session.selectedClaudeEffortRaw
            parameters = session.acpModelParameterSelections
            itemsRevision = session.sourceItemsRevision
            handoff = session.pendingHandoff
            cancellationGeneration = session.stopState.cancellationGeneration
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
    /// reserve the largest one a link can carry, inside whatever context a first message adds.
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
                count: DomainAgentSessionLinkTextBudget.messageMaxBytes + AgentSessionLinkMessageEnvelope.framingMaxByteCount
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
                state: session.runState, originalSlot: session.pendingHandoff, stale: false,
                source: source, reference: reference, budget: budget
            )
            guard !carriers.projection.turnIndices.isEmpty else {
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
