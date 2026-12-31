import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionHandoffRuntime {
    struct ProviderSwitchDestination {
        struct ParameterChange {
            let writes: [ACPModelParameterSelection]
            let selections: [ACPModelParameterSelection]
        }

        let agent: AgentProviderKind
        let model: String
        /// Nil when the source has no history to hand over; nothing is staged then.
        let payload: String?
        let cutoff: UUID?
        let parameters: ParameterChange?
        var reasoningEffortRaw: String?
    }

    enum ProviderSwitchCommit {
        case replace(ProviderSwitchDestination)
        case discard
    }

    enum ProviderSwitchCommitResult {
        /// Nothing was staged.
        case refused
        /// The save failed before writing, so the original state was put back.
        case rolledBack(String)
        /// On disk. Not current when the session lost its writer or workspace during the save.
        case saved(isCurrent: Bool)
        /// Staged in memory; the write failed, or could not be rolled back, and may not have landed.
        case unconfirmed(String)
    }

    func detachProviderForSwitch(
        claim: AgentSessionComposerSubmitClaim, mutationID: UUID,
        retirementOverride: (@AgentSessionActor (AgentTabSession) async -> Void)?
    ) -> (@AgentSessionActor () async -> Void)? {
        guard let command = claim.command, switchWriterIsCurrent(claim, mutationID: mutationID),
              !command.writer.session.subscriptionAccountBinding.blocksProviderOperations,
              providerSwitchMutation?.phase == .preparing, let host = claim.scope.executableHost,
              host.computerUseAllowsProviderDetach(command.writer.session),
              updateProviderSwitchMutation(mutationID, phase: .detached)
        else { return nil }
        return host.detachProviderResourcesForRetirement(command.writer.session, retirementOverride: retirementOverride)
    }

    /// Stage and persist an already-prepared switch against the original writer. An error after
    /// the write boundary leaves the result staged because the write may have taken effect.
    func commitProviderSwitch(
        _ change: ProviderSwitchCommit, claim: AgentSessionComposerSubmitClaim, mutationID: UUID,
        rollback: ProviderSwitchRollback, message: String,
        presentFailure: @AgentSessionActor (String) async -> Bool,
        beforeSave: (@AgentSessionActor (AgentTabSession) -> Void)?
    ) async -> ProviderSwitchCommitResult {
        guard let command = claim.command, switchWriterIsCurrent(claim, mutationID: mutationID) else { return .refused }
        let session = command.writer.session
        let owner = command.writer.scope
        guard !session.subscriptionAccountBinding.blocksProviderOperations,
              session.pendingHandoff == rollback.handoff else { return .refused }
        let outcome: String
        switch change {
        case let .replace(destination):
            guard providerSwitchMutation?.phase == .detached,
                  let host = owner.executableHost, let links = owner.linkExecution else { return .refused }
            guard host.modelDestinationPolicy(for: session) == .unrestricted else { return .refused }
            host.clearProviderContextForProviderSwitch(session)
            session.selectedAgent = destination.agent
            session.selectedModelRaw = destination.model
            if destination.agent.usesClaudeTooling,
               let effort = ClaudeModelSpecifier(raw: destination.model).explicitEffortLevel
            {
                session.selectedClaudeEffortRaw = effort.rawValue
            }
            if destination.agent != rollback.agent || destination.model != rollback.model {
                session.selectedReasoningEffortRaw = destination.reasoningEffortRaw
            }
            session.permissionProfile = host.permissionProfile(for: session, switchingTo: destination.agent)
            if let parameters = destination.parameters {
                session.recordAcceptedACPModelParameterWrite(parameters.writes)
                session.acpModelParameterSelections = parameters.selections
            }
            if let payload = destination.payload {
                session.pendingHandoff = .init(
                    payload: payload, createdAt: Date(), sourceItemID: destination.cutoff,
                    providerSwitchDelivery: .ready
                )
            } else {
                // `.ready` without a payload would fail every later send as needing review.
                session.pendingHandoff.clearAfterSend()
            }
            links.agentSessionLinkReoweSupplementForRebuiltProviderContext(for: session)
            outcome = "applied"
        case .discard:
            guard providerSwitchMutation?.phase == .preparing, rollback.handoff.providerSwitchDelivery != nil,
                  providerSwitchTransitionAdmission(session, ownsComposerClaim: true, resolvingHandoff: rollback.handoff).isAdmissible(forcing: false)
            else { return .refused }
            session.pendingHandoff.clearAfterSend()
            outcome = "discarded"
        }

        let staged = session.pendingHandoff
        let stagedProfile = session.permissionProfile
        let notice = AgentChatItem.system(
            message, sequenceIndex: session.nextSequenceIndex,
            recoveryDiagnostic: .init(reason: "providerSwitch", outcome: outcome, text: message)
        )
        session.appendItem(notice)
        session.isDirty = true
        _ = updateProviderSwitchMutation(mutationID, phase: .staged)
        owner.presentation.bindingChanged(session)
        beforeSave?(session)
        var phase: AgentSessionRequiredSavePhase = .beforeWrite
        let result = await owner.persistence.flushSaveRequired(writer: command.writer, observingSavePhase: { phase = $0 })
        switch result {
        case .success:
            guard switchWriterIsCurrent(claim, mutationID: mutationID), session.pendingHandoff == staged else {
                return .saved(isCurrent: false)
            }
            owner.presentation.bindingChanged(session)
            return .saved(isCurrent: true)
        case let .failure(failure):
            var isRolledBack = false
            if switchWriterIsCurrent(claim, mutationID: mutationID), session.pendingHandoff == staged {
                if phase == .beforeWrite {
                    if session.mcpControlActivationGeneration == rollback.controlGeneration, session.permissionProfile == stagedProfile {
                        session.permissionProfile = rollback.permissionProfile
                    } else if let host = owner.executableHost {
                        // MCP control or its policy changed since, so the captured profile is obsolete.
                        session.permissionProfile = host.permissionProfile(for: session, switchingTo: rollback.agent)
                    }
                    rollback.restore(session)
                    removeProviderSwitchNotice(noticeID: notice.id, from: session)
                    isRolledBack = true
                }
                if await !presentFailure(failure.message) {
                    session.appendItem(.error(failure.message, sequenceIndex: session.nextSequenceIndex))
                }
                owner.presentation.bindingChanged(session)
            } else {
                _ = await presentFailure(failure.message)
            }
            if isRolledBack { return .rolledBack(failure.message) }
            return .unconfirmed(failure.message)
        }
    }

    /// A restart, Stop or failed save can leave it unknown whether the last message reached the new provider.
    /// That message is never sent again. A newly sent one starts an empty thread, because the old one may hold it.
    /// The caller holds the composer claim and checks its input again afterwards. One save clears the thread and makes the handover ready, so it is
    /// never ready beside a thread that may have received it.
    func renewUnconfirmedProviderSwitch(
        for session: AgentTabSession, isCurrent: @AgentSessionActor () -> Bool
    ) async -> AgentSessionLinkSendFailure? {
        guard AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) else { return nil }
        guard let owner = scope, let command = try? owner.admit(session: session) else { return .targetStopped }
        let rollback = ProviderSwitchRollback(session)
        func refusal() -> AgentSessionLinkSendFailure? {
            guard command.isCurrent, isCurrent(), !Task.isCancelled, session.pendingHandoff == rollback.handoff else { return .targetStopped }
            return session.runState.isActive || session.activeRunOwnership != nil ? .targetNotIdle : nil
        }
        if let refusal = refusal() { return refusal }
        guard let host = owner.executableHost, let links = owner.linkExecution,
              !session.subscriptionAccountBinding.blocksProviderOperations,
              host.computerUseAllowsProviderDetach(session) else { return .providerSwitchUnconfirmed }
        let retire = host.detachProviderResourcesForRetirement(session)
        _ = await Self.awaitProviderSwitchDeadline { await retire()
            return true
        }
        if let refusal = refusal() { return refusal }

        host.clearProviderContextForProviderSwitch(session)
        links.agentSessionLinkReoweSupplementForRebuiltProviderContext(for: session)
        session.pendingHandoff.providerSwitchDelivery = .ready
        session.pendingHandoff.isStagedForSend = false
        session.pendingHandoff.providerSwitchDispatch = nil
        let renewed = session.pendingHandoff
        let text = "Delivery of the previous message was not confirmed. It may already have been acted on."
        let notice = AgentChatItem.system(
            text, sequenceIndex: session.nextSequenceIndex,
            recoveryDiagnostic: .init(reason: "providerSwitch", outcome: "unconfirmed", text: text)
        )
        session.appendItem(notice)
        session.isDirty = true
        let saved = await owner.persistence.flushSaveRequired(writer: command.writer)
        guard command.writer.isCurrent, session.pendingHandoff == renewed else { return .targetStopped }
        defer { owner.presentation.bindingChanged(session) }
        if case .failure = saved {
            rollback.restore(session)
            removeProviderSwitchNotice(noticeID: notice.id, from: session)
            return .persistenceFailed
        }
        return nil
    }

    func providerSwitchSourceRunIsLive(_ session: AgentTabSession) -> Bool {
        session.runState.isActive || session.agentTask != nil || session.runState.isTerminalForCommit
    }

    /// Whether the source transcript is safe to project: no live run, no agent task, and no
    /// terminal commit still publishing. `isTerminalForCommit` alone is not unsettled — a fully
    /// committed .cancelled run must not count as live forever.
    func providerSwitchSourceIsSettled(_ session: AgentTabSession) -> Bool {
        !session.runState.isActive && session.agentTask == nil && !session.terminalCommitInProgress
            && session.activeRunOwnership == nil && session.composerState.dispatchingFiles.isEmpty
            && scope?.attachments.hasUnsettledFiles(for: session) != true
    }

    func providerSwitchRequireIdle(
        for session: AgentTabSession,
        deadlineSeconds: TimeInterval = AgentRunStopState.managedStopDeadlineSeconds,
        expiry: (@Sendable () async -> Void)? = nil,
        testIdleProbe: (@AgentSessionActor (AgentTabSession) async throws -> Void)? = nil
    ) async -> String? {
        let result: String?? = await Self.awaitProviderSwitchDeadline(seconds: deadlineSeconds, expiry: expiry) {
            do {
                if let testIdleProbe {
                    try await testIdleProbe(session)
                    return nil as String?
                }
                try await AgentSessionWorktreeRuntime.requireIdleProvider(session)
                return nil as String?
            } catch { return error.localizedDescription }
        }
        switch result {
        case let .some(reason): return reason
        case .none: return AgentSessionLinkSendFailure.targetNotIdle.message
        }
    }

    /// Resolves the authoritative transcript used for handoff payloads and destination
    /// migration. Prefer the structured transcript because historical/compacted rows
    /// can be absent from the mutable `items` suffix.
    func resolvedHandoffSourceTranscript(
        for session: AgentTabSession,
        upToItemID: UUID?
    ) -> AgentTranscript? {
        scope?.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        let hasStructuredTranscript = !session.transcript.turns.isEmpty

        if let upToItemID {
            if hasStructuredTranscript {
                return AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: session.transcript)
                    ? session.transcript
                    : nil
            }

            let itemTranscript = Self.fallbackHandoffTranscript(from: session.items)
            if AgentTranscriptIO.isValidHandoffExportCutoffRowID(upToItemID, in: itemTranscript) {
                return itemTranscript
            }

            return nil
        }

        if !hasStructuredTranscript, !session.items.isEmpty {
            return Self.fallbackHandoffTranscript(from: session.items)
        }

        return session.transcript
    }

    nonisolated static func fallbackHandoffTranscript(from items: [AgentChatItem]) -> AgentTranscript {
        AgentTranscriptIO.buildTranscript(
            from: items,
            nextSequenceIndex: (items.map(\.sequenceIndex).max() ?? -1) + 1,
            policy: .canonical,
            compact: false
        )
    }

    func captureHandoffSourceWorktreeSnapshot(
        sourceTabID: UUID,
        sourceSession: AgentTabSession,
        worktreeBindingState: @AgentSessionActor (UUID, UUID) -> AgentSessionWorktreeBindingState
    ) throws -> AgentModeHandoffSourceWorktreeSnapshot {
        guard let sourceSessionID = sourceSession.activeAgentSessionID else {
            // Worktree bindings are only installed on a bound session identity, so a source without
            // one has never been bound and keeps the existing primary-checkout Handoff behavior.
            guard sourceSession.worktreeBindings.isEmpty else {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source conversation's worktree authority is unavailable."
                )
            }
            return AgentModeHandoffSourceWorktreeSnapshot(sourceSessionID: nil, bindings: [])
        }
        guard !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation is changing its execution location. Try again after it settles."
            )
        }
        // Hydrated-empty is genuinely unbound; unhydrated or unresolvable authority is unknown and
        // must not be mistaken for the primary checkout.
        guard case let .hydrated(bindings) = worktreeBindingState(sourceSessionID, sourceTabID) else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's worktree authority could not be resolved."
            )
        }
        if !bindings.isEmpty {
            do {
                try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(bindings)
            } catch {
                throw AgentSessionError.handoffExecutionLocationUnavailable(
                    "The source worktree is no longer available: \(error.localizedDescription)"
                )
            }
        }
        return AgentModeHandoffSourceWorktreeSnapshot(sourceSessionID: sourceSessionID, bindings: bindings)
    }

    func revalidateHandoffSourceWorktreeSnapshot(
        _ snapshot: AgentModeHandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: AgentTabSession,
        worktreeBindingState: @AgentSessionActor (UUID, UUID) async -> AgentSessionWorktreeBindingState
    ) async throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSessionID = snapshot.sourceSessionID,
              scope?.sessions[sourceTabID] === sourceSession,
              sourceSession.activeAgentSessionID == sourceSessionID,
              !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree,
              case let .hydrated(currentBindings) = await worktreeBindingState(sourceSessionID, sourceTabID),
              scope?.sessions[sourceTabID] === sourceSession,
              sourceSession.activeAgentSessionID == sourceSessionID,
              !sourceSession.worktreeBindingTransitionInProgress,
              !sourceSession.isChangingExecutionLocation,
              !sourceSession.isPreparingInitialWorktree,
              currentBindings.count == snapshot.bindings.count,
              AgentSessionWorktreeRuntime.executionRootMappings(currentBindings)
              == AgentSessionWorktreeRuntime.executionRootMappings(snapshot.bindings)
        else {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source conversation's execution location changed during Handoff. Try again."
            )
        }
        do {
            try AgentWorktreeRuntimeWorkspaceResolver.validateBindingsAvailable(currentBindings)
        } catch {
            throw AgentSessionError.handoffExecutionLocationUnavailable(
                "The source worktree is no longer available: \(error.localizedDescription)"
            )
        }
        return currentBindings
    }

    func configureHandoffDestinationSession(
        _ destSession: AgentTabSession,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?,
        sourceAgent: AgentProviderKind,
        sourceModel: String,
        sourceParameters: [ACPModelParameterSelection],
        sourceAutoEditEnabled: Bool,
        migratedItems: [AgentChatItem],
        payload: String,
        upToItemID: UUID
    ) {
        destSession.selectedAgent = destinationAgent
        destSession.selectedModelRaw = destinationModelRaw
        destSession.selectedReasoningEffortRaw = destinationReasoningEffortRaw
        if destinationAgent == sourceAgent,
           ACPAIModelCatalog.normalizedCursorModelAlias(destinationModelRaw)
           == ACPAIModelCatalog.normalizedCursorModelAlias(sourceModel)
        {
            destSession.acpModelParameterSelections = sourceParameters
        }
        destSession.autoEditEnabled = sourceAutoEditEnabled
        destSession.replaceItems(migratedItems)
        destSession.hasSentFirstMessage = migratedItems.contains { $0.kind == .user }
        destSession.pendingHandoff = AgentPendingHandoffState(
            payload: payload,
            createdAt: Date(),
            sourceItemID: upToItemID,
            defersProviderLockUntilSend: true,
            isStagedForSend: false
        )
    }

    func stageHandoffDestinationDurableExecutionGate(on destSession: AgentTabSession) {
        destSession.pendingHandoff.executionLocationFailure = AgentSession.incompleteHandoffExecutionLocationMessage
        destSession.isDirty = true
        destSession.saveDebounceTask?.cancel()
        destSession.saveDebounceTask = nil
    }

    func clearHandoffDestinationDurableExecutionGate(on destSession: AgentTabSession) {
        destSession.pendingHandoff.executionLocationFailure = nil
        destSession.isDirty = true
    }

    func withHandoffWorktreeInstallGate(
        on destSession: AgentTabSession,
        body: @AgentSessionActor () async throws -> Void
    ) async throws {
        destSession.isInstallingHandoffWorktreeBindings = true
        destSession.isPreparingInitialWorktree = true
        destSession.saveDebounceTask?.cancel()
        destSession.saveDebounceTask = nil
        defer {
            destSession.isInstallingHandoffWorktreeBindings = false
            destSession.isPreparingInitialWorktree = false
        }
        try await body()
    }

    typealias BeforeInstallHook = @AgentSessionActor () async -> Void

    func installHandoffDestinationWorktreeBindings(
        _ snapshot: AgentModeHandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSession: AgentTabSession,
        destinationTabID: UUID,
        destinationSession: AgentTabSession,
        worktreeBindingState: @AgentSessionActor (UUID, UUID) async -> AgentSessionWorktreeBindingState,
        transitionBindings: @AgentSessionActor ([AgentSessionWorktreeBinding], UUID) async throws -> Void,
        beforeInstall: BeforeInstallHook? = nil
    ) async throws {
        await beforeInstall?()
        try Task.checkCancellation()
        let installBindings = try await revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            worktreeBindingState: worktreeBindingState
        )
        guard scope?.sessions[destinationTabID] === destinationSession,
              let destinationSessionID = destinationSession.activeAgentSessionID,
              destinationSessionID != snapshot.sourceSessionID,
              destinationSession.worktreeBindings.isEmpty
        else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        let stagedHandoff = destinationSession.pendingHandoff
        let destinationBindingToken = destinationSession.currentRestorationBindingToken
        try await transitionBindings(installBindings, destinationSessionID)
        guard scope?.sessions[destinationTabID] === destinationSession,
              destinationSession.currentRestorationBindingToken == destinationBindingToken,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        // The fresh destination has no provider runtime to recover; the transition's resume-recovery
        // staging must never replace the Handoff payload staged for its first send.
        if destinationSession.pendingHandoff != stagedHandoff {
            destinationSession.pendingHandoff = stagedHandoff
            destinationSession.isDirty = true
        }
        guard scope?.sessions[destinationTabID] === destinationSession,
              destinationSession.activeAgentSessionID == destinationSessionID,
              destinationSession.worktreeBindings == installBindings
        else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        // The transition awaited; the payload and mappings must still describe the same source.
        _ = try await revalidateHandoffSourceWorktreeSnapshot(
            snapshot,
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            worktreeBindingState: worktreeBindingState
        )
    }

    func continueFreshAfterClaudeOverflow(
        tabID: UUID,
        expectedHoldID: UUID,
        claudeCoordinator: ClaudeAgentModeCoordinator,
        onBindingsChanged: (@AgentSessionActor (AgentTabSession) -> Void)? = nil
    ) async -> Bool {
        guard let session = scope?.sessions[tabID] else { return false }
        return await continueFreshAfterClaudeOverflow(
            session,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator,
            onBindingsChanged: onBindingsChanged
        )
    }

    /// Prepare the next *user* message to start a new provider conversation after Claude context
    /// overflow. This action sends nothing and commits the cleared resumable ID and staged handoff
    /// under one composer claim.
    func continueFreshAfterClaudeOverflow(
        _ session: AgentTabSession,
        expectedHoldID: UUID,
        claudeCoordinator: ClaudeAgentModeCoordinator,
        onBindingsChanged: (@AgentSessionActor (AgentTabSession) -> Void)? = nil
    ) async -> Bool {
        guard let owner = scope, let links = owner.linkExecution,
              let hold = session.activeClaudeContextAutoWakeHold, hold.id == expectedHoldID,
              let conversation = session.providerSessionID,
              session.selfCompactState.active == nil, !links.hasPendingSelfCompactEffects(for: session),
              let target = links.makeComposerSubmitTarget(tabID: session.tabID, session: session),
              let claim = links.claimComposerSubmitAttempt(.init(
                  id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
              ))
        else { return false }
        defer { links.releaseComposerSubmitClaim(claim) }
        guard let command = claim.command, links.composerSubmitClaimIsCurrent(claim) else { return false }
        let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: command.isCurrent, isClosing: false,
            ignoresComposerSubmissionInFlight: true
        )
        guard AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness) == .ready,
              !AgentSessionLinkExecutionRuntime.agentSessionLinkCompactHasQueuedProviderWork(session),
              let preparation = prepareRecovery(for: session, sourceTabName: "", transcriptXML: "")
        else { return false }

        let priorHandoff = session.pendingHandoff
        let oldCleanup = session.providerCleanupHandle
        let fence = AgentRunStartStopFence(session: session)
        guard let staged = stageRecovery(preparation, initialThreadContextBlock: nil, overflowRecovery: true)
        else { return false }
        // Commit the resumable ID and staged handoff in the same save, under the same composer
        // claim. Detached shutdown cannot restore the old ID or capture the replacement process.
        claudeCoordinator.prepareFreshConversationAfterOverflow(session)
        let row = AgentChatItem.system("Fresh Claude conversation prepared. Send a new message to continue in this session.", sequenceIndex: session.nextSequenceIndex)
        session.appendItem(row)
        let saved = await links.flushSaveRequired(writer: command.writer)
        guard command.isCurrent, links.composerSubmitClaimIsCurrent(claim),
              !session.runState.isActive, session.providerSessionID == nil, session.pendingHandoff == staged
        else { return false }
        let notifyBindings: @AgentSessionActor (AgentTabSession) -> Void = onBindingsChanged ?? { owner.presentation.bindingChanged($0) }
        switch saved {
        case .success:
            session.clearClaudeContextAutoWakeHold(matching: hold)
            session.contextUsageSnapshot = nil
            session.contextCompactedAt = nil
            session.noteLiveContextUsageReport(contextUsedTokens: nil, promptTokens: nil, modelContextWindow: 0)
            notifyBindings(session)
            return fence.permitsStart(of: session)
        case .failure:
            session.providerSessionID = conversation
            session.providerCleanupHandle = oldCleanup
            session.pendingHandoff = priorHandoff
            if let index = session.items.firstIndex(where: { $0.id == row.id }) {
                _ = session.removeItem(at: index)
            }
            _ = await links.flushSaveRequired(writer: command.writer)
            notifyBindings(session)
            return false
        }
    }

    private func switchWriterIsCurrent(_ claim: AgentSessionComposerSubmitClaim, mutationID: UUID) -> Bool {
        guard let command = claim.command, let mutation = providerSwitchMutation, mutation.id == mutationID,
              mutation.writer == command.identity, claim.scope.handoff === self,
              claim.scope.submissions.isCurrent(claim), command.isCurrent,
              let host = claim.scope.executableHost else { return false }
        #if DEBUG
            return host.workspaceActivation?.owns(scope: claim.scope, route: host.route) ?? true
        #else
            return host.workspaceActivation?.owns(scope: claim.scope, route: host.route) ?? false
        #endif
    }

    private func removeProviderSwitchNotice(noticeID: UUID, from session: AgentTabSession) {
        if let index = session.items.firstIndex(where: { $0.id == noticeID }) { _ = session.removeItem(at: index) }
        for turn in session.transcript.turns.indices {
            for span in session.transcript.turns[turn].responseSpans.indices {
                session.transcript.turns[turn].responseSpans[span].activities.removeAll { $0.id == noticeID }
            }
            session.transcript.turns[turn].summary?.recoveryDiagnostics?.removeAll { $0.id == noticeID }
        }
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session)
    }

    @AgentSessionActor
    struct ProviderSwitchRollback {
        let agent: AgentProviderKind
        let model: String
        let effort: String?
        let claudeEffort: String?
        let parameters: [ACPModelParameterSelection]
        let permissionProfile: AgentProviderPermissionProfile
        let controlGeneration: UInt64
        let providerID: String?
        let cleanup: ProviderConversationCleanupHandle?
        let codexID: String?
        let rollout: String?
        let codexInstructionMode: CodexThreadInstructionMode?
        let codexContextWindowSelectionRaw: String?
        let codexWindowResumeThreadID: String?
        let codexModel: String?
        let codexEffort: String?
        let computerUseActivation: CodexComputerUseActivation?
        // In-flight arming IDs belong to the async arming call, not rollback.
        let context: AgentTabSession.ProviderSwitchContextSnapshot
        let handoff: AgentPendingHandoffState

        init(_ session: AgentTabSession) {
            agent = session.selectedAgent
            model = session.selectedModelRaw
            effort = session.selectedReasoningEffortRaw
            claudeEffort = session.selectedClaudeEffortRaw
            parameters = session.acpModelParameterSelections
            permissionProfile = session.permissionProfile
            controlGeneration = session.mcpControlActivationGeneration
            providerID = session.providerSessionID
            cleanup = session.providerCleanupHandle
            codexID = session.codexConversationID
            rollout = session.codexRolloutPath
            codexInstructionMode = session.codexInstructionMode
            codexContextWindowSelectionRaw = session.codexContextWindowSelectionRaw
            codexWindowResumeThreadID = session.codexWindowResumeThreadID
            codexModel = session.codexModel
            codexEffort = session.codexReasoningEffort
            computerUseActivation = session.pendingCodexComputerUseActivation
            context = session.captureProviderSwitchContext()
            handoff = session.pendingHandoff
        }

        /// Leaves the permission profile alone: only the commit knows whether it still owns it.
        func restore(_ session: AgentTabSession) {
            session.selectedAgent = agent
            session.selectedModelRaw = model
            session.selectedReasoningEffortRaw = effort
            session.selectedClaudeEffortRaw = claudeEffort
            session.acpModelParameterSelections = parameters
            session.providerSessionID = providerID
            session.providerCleanupHandle = cleanup
            session.codexConversationID = codexID
            session.codexRolloutPath = rollout
            session.codexInstructionMode = codexInstructionMode
            session.codexContextWindowSelectionRaw = codexContextWindowSelectionRaw
            session.codexWindowResumeThreadID = codexWindowResumeThreadID
            session.codexModel = codexModel
            session.codexReasoningEffort = codexEffort
            session.pendingCodexComputerUseActivation = computerUseActivation
            session.restoreProviderSwitchContext(context)
            session.pendingHandoff = handoff
            session.isDirty = true
        }
    }
}

extension AgentSessionRuntimeHost {
    /// Transfers runtime ownership without suspension. The returned cleanup touches only captured
    /// instances, so a deadline may stop waiting without retiring a same-tab successor.
    func detachProviderResourcesForRetirement(
        _ session: AgentTabSession, retirementOverride: (@AgentSessionActor (AgentTabSession) async -> Void)? = nil
    ) -> (@AgentSessionActor () async -> Void) {
        let provider = session.provider
        session.provider = nil
        let acp = session.acpController
        session.acpController = nil
        let codex = codexCoordinator.detachForWorkspaceSwitchFinalizeSync(session, runIDs: [])
        let claude = claudeCoordinator.detachForWorkspaceSwitchFinalizeSync(session)
        let codexCoordinator = codexCoordinator
        let claudeCoordinator = claudeCoordinator
        return {
            if let retirementOverride {
                await retirementOverride(session)
                return
            }
            if let provider {
                await provider.dispose()
            }
            if let acp {
                await acp.cancelPrompt()
                await acp.shutdown()
            }
            if let codex {
                await codexCoordinator.retireDetachedControllerForWorkspaceSwitch(codex)
            }
            if let claude {
                await claudeCoordinator.retireDetachedControllerForWorkspaceSwitch(claude, discardedSession: session)
            }
        }
    }

    /// The profile a switch to `agent` will run under. Sessions under MCP control follow the
    /// sub-agent policy for that provider; every other session keeps its own profile.
    func permissionProfile(
        for session: AgentTabSession, switchingTo agent: AgentProviderKind
    ) -> AgentProviderPermissionProfile {
        guard session.mcpControlContext != nil else { return session.permissionProfile }
        return providerBindingService.permissionProfileForMCPActivation(isSubagent: true, provider: agent.providerBindingID)
    }

    fileprivate func clearProviderContextForProviderSwitch(_ session: AgentTabSession) {
        codexCoordinator.clearCodexSessionState(session)
        claudeCoordinator.rotateClaudeRuntimeEpoch(for: session)
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        session.contextUsageSnapshot = nil
        session.contextCompactedAt = nil
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        AgentModeProcessRunIdentity.clearProcessRunID(for: session)
    }
}
