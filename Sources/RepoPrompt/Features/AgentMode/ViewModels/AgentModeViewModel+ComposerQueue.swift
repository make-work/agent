import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

extension AgentTabSession {
    func userQueuedComposerMessages(canPromote: (AgentQueuedComposerTurn) -> Bool) -> [AgentQueuedComposerMessageProps] {
        pendingInstructions.compactMap { instruction in
            guard let turn = instruction.queuedTurn else { return nil }
            return AgentQueuedComposerMessageProps(
                id: turn.id, displayText: turn.displayText, attachmentCount: turn.attachments.count, taggedFileCount: turn.tags.count,
                workflowName: turn.workflow?.displayName, isReserved: terminalCommitInProgress || mcpFollowUpRunPending,
                canPromoteNow: canPromote(turn), sendsWhenReady: turn.delivery == .steerWhenReady && steersWithoutInterrupting
            )
        }
    }
}

extension AgentModeViewModel {
    enum QueueComposerMessageResult: Equatable {
        case queued
        case notEligible
        case refused(message: String)
    }

    private func canEditQueue(_ session: TabSession) -> Bool {
        guard !runtimeSessionStore.isRetiring, !runtimeSessionStore.hasReleasedWriterClaims else { return false }
        let rewrite = repromptOperations[session.tabID]?.phase
        // A handover keeps its marker until the new provider accepts the first prompt. Input can wait behind it.
        let handover = session.pendingHandoff.providerSwitchDelivery
        return rewrite?.isBusy != true && rewrite != .clarifying
            && !session.isComposerSubmissionInFlight && !session.terminalCommitInProgress
            && !session.mcpFollowUpRunPending && !session.isPreparingInitialWorktree
            && !session.isChangingExecutionLocation && !session.bindingTransitionInProgress
            && !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
            && session.operationAdmissionFailureMessage == nil
            && (handover == nil || (handover == .sending && session.runState.isActive))
    }

    func canQueueComposerMessage(for session: TabSession) -> Bool {
        guard canEditQueue(session), session.runState.isActive else { return false }
        if session.runState == .waitingForUser {
            guard runtimeSessionStore.linkExecution?.inputRouting(
                for: session, hasImages: !session.pendingFileAttachments.isEmpty
            ).composer == .followUp else { return false }
        }
        if session.selectedAgent == .codexExec {
            return !session.isCodexComputerUseArmed && session.codexControllerFeatureState?.computerUseEnabled != true
                && !codexCoordinator.isCodexCompactionInFlight(session: session)
        }
        return session.selectedAgent.usesClaudeNativeRuntime || session.selectedAgent.acpProviderID != nil
    }

    /// Return goes straight to the agent unless it cannot be delivered now or would overtake a waiting message.
    func returnMustWait(for session: TabSession) -> Bool {
        guard session.runState.isActive, let links = runtimeSessionStore.linkExecution else { return false }
        switch links.inputRouting(for: session, hasImages: !session.pendingFileAttachments.isEmpty).composer {
        case .followUp: return true
        case .steer:
            return session.acpSteerSlotIsTaken || session.pendingHandoff.providerSwitchDelivery == .sending
                || session.pendingInstructions.contains { $0.queuedTurn?.delivery == .steerWhenReady }
        case .codex, .start, .waitingInstruction, .restartClaudeForImages: return false
        }
    }

    func canPromoteQueuedComposerMessage(_ turn: AgentQueuedComposerTurn, for session: TabSession) -> Bool {
        guard canEditQueue(session), session.pendingHandoff.providerSwitchDelivery == nil,
              !runtimeSessionStore.continuation.hasPendingStarts(for: session),
              let links = runtimeSessionStore.linkExecution else { return false }
        switch links.inputRouting(for: session, hasImages: !turn.attachments.isEmpty).composer {
        case .start, .waitingInstruction: return true
        case .steer: return !session.acpSteerSlotIsTaken
        case .codex: return !session.runState.isActive || (session.runState == .running && canQueueComposerMessage(for: session))
        case .restartClaudeForImages, .followUp: return false
        }
    }

    private func publishQueueChange(_ session: TabSession) {
        session.isDirty = true
        updateBindingsFromSession(session)
        persistenceRuntime.scheduleSave(for: session.tabID)
        requestUIRefresh(tabID: session.tabID, urgent: true)
    }

    /// Enqueues the composer's current input onto the session's existing turn-boundary queue
    /// without materializing a `.user` transcript row until dispatch.
    @discardableResult
    func enqueueComposerMessage(
        tabID: UUID,
        rawDraftSnapshot: String? = nil,
        delivery: AgentQueuedComposerTurn.Delivery = .afterTurn
    ) -> QueueComposerMessageResult {
        guard let session = sessions[tabID] else { return .notEligible }
        let files = session.pendingFileAttachments
        let taggedFiles = session.pendingTaggedFileAttachments
        let isReturn = delivery == .steerWhenReady
        if isReturn, !returnMustWait(for: session) { return .notEligible }
        // The ordinary send path can still take text. It refuses files that cannot be steered.
        let keepsDraft = isReturn && (!files.isEmpty || !taggedFiles.isEmpty)
        if session.selectedAgent == .codexExec,
           session.runState.isActive,
           session.codexControllerFeatureState?.computerUseEnabled == true
        {
            return .refused(message: "Computer Use sessions cannot queue follow-up turns.")
        }
        if session.hasDraftIntake {
            return .refused(message: "Wait for the attachment to finish importing before queueing this message.")
        }
        guard canQueueComposerMessage(for: session) else {
            return keepsDraft ? .refused(message: "Cannot queue this message right now. Your draft is unchanged.") : .notEligible
        }
        if let reason = composerSubmitDisabledReason(tabID: tabID, session: session) {
            return .refused(message: reason)
        }

        let rawDraft = rawDraftSnapshot ?? draftRuntime.text(for: tabID)
        let trimmedText = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || !files.isEmpty || !taggedFiles.isEmpty || session.selectedWorkflow != nil else {
            return .notEligible
        }
        if let nativeSlash = resolvedNativeSlashCommand(in: trimmedText, session: session) {
            if isReturn, !keepsDraft { return .notEligible }
            return .refused(
                message: "Run /\(nativeSlash.command.rawValue) after the current turn finishes."
            )
        }
        let activeWorkflow = session.selectedWorkflow
        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: runtimeHost.effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) {
            return .refused(message: reason.message)
        }
        if let validationFailure = validateSlashSkillUsage(
            in: trimmedText,
            activeWorkflow: activeWorkflow,
            agentKind: session.selectedAgent
        ), case let .blocked(message) = validationFailure {
            return .refused(message: message)
        }

        let composedBaseText = composeOrdinaryUserTurnText(
            trimmedText,
            computerUseArmed: false,
            includesInterview: false,
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: GlobalSettingsStore.shared.showBuiltInWorkflowCleanupGuidance()
        )
        let workflowGeneration = session.userWorkflowSelectionMutationGeneration

        let turn = AgentQueuedComposerTurn(
            displayText: trimmedText, attachments: files, tags: taggedFiles, workflow: activeWorkflow,
            workflowGeneration: workflowGeneration, delivery: delivery
        )
        let firstAfterTurn = isReturn ? session.pendingInstructions.firstIndex { $0.queuedTurn?.delivery == .afterTurn } : nil
        session.pendingInstructions.insert(.init(
            providerText: composedBaseText, localDraftText: rawDraft, stopFence: AgentRunStartStopFence(session: session),
            skipsSlashExpansion: activeWorkflow != nil, queuedTurn: turn
        ), at: firstAfterTurn ?? session.pendingInstructions.endIndex)
        session.composerState.recoveredQueue.removeAll()
        session.noteAcceptedTaskInput()
        let fileIDs = Set(files.map(\.id))
        let tagIDs = Set(taggedFiles.map(\.id))
        session.pendingFileAttachments.removeAll { fileIDs.contains($0.id) }
        session.pendingTaggedFileAttachments.removeAll { tagIDs.contains($0.id) }
        if session.userWorkflowSelectionMutationGeneration == workflowGeneration {
            session.selectedWorkflow = nil
            if currentTabID == tabID { selectedWorkflow = nil }
        }
        if sessions[tabID] === session, session.draftText.utf8.elementsEqual(rawDraft.utf8) {
            storeDraftText(for: tabID, "")
        }
        publishQueueChange(session)
        if let workspaceID = persistenceRuntime.composition?.workspaceID {
            // The unsent-text file just let go of this message, so the chat's file must not wait for a pause.
            Task { [persistenceRuntime] in _ = await persistenceRuntime.flushSaveRequired(for: tabID, workspaceID: workspaceID) }
        }
        if isReturn {
            // The user just asked to steer, so this may interrupt.
            sendReadyMessages(in: session, mayInterrupt: true)
            if session.pendingInstructions.contains(where: { $0.queuedTurn?.id == turn.id }) {
                composerSubmitRuntime.releaseInputWaits(for: session, message: nil, host: runtimeHost)
            }
        }
        return .queued
    }

    /// Sends the oldest waiting message if this moment is safe, then continues once it is accepted.
    /// Never loop here: a refused promotion can leave its message in the queue.
    func sendReadyMessages(in session: TabSession, mayInterrupt: Bool) {
        guard sessions[session.tabID] === session, session.runState.isActive,
              mayInterrupt || session.runState == .waitingForUser || session.steersWithoutInterrupting,
              let turn = session.pendingInstructions.lazy.compactMap(\.queuedTurn).first(where: { $0.delivery == .steerWhenReady }),
              canPromoteQueuedComposerMessage(turn, for: session) else { return }
        _ = promoteQueuedComposerMessageToSteer(tabID: session.tabID, id: turn.id, mayInterrupt: mayInterrupt) { [weak self] in
            self?.sendReadyMessages(in: session, mayInterrupt: mayInterrupt)
        }
    }

    /// Cancels an unreserved queued composer message and restores its draft, tagged files,
    /// and generation-matched workflow back into the composer.
    @discardableResult
    func cancelQueuedComposerMessage(tabID: UUID, id: UUID) -> Bool {
        guard let session = sessions[tabID], canEditQueue(session),
              let index = session.pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }),
              session.pendingInstructions[index].stopFence?.binding == session.persistentSessionBindingIdentity,
              let turn = session.pendingInstructions[index].queuedTurn else { return false }
        let instruction = session.pendingInstructions.remove(at: index)
        draftRuntime.restoreRejectedSubmission(
            session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""), attachments: turn.attachments, taggedFiles: turn.tags,
            workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration, message: "Returned queued message to the composer"
        )
        if !turn.attachments.isEmpty, sessions[tabID] === session,
           instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        {
            AgentSessionDraftRuntime.preserveQueuedEditor(session)
        }
        if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
        publishQueueChange(session)
        return true
    }

    /// Send the captured input through the same steering route as Return, without consuming a newer draft.
    func promoteQueuedComposerMessageToSteer(
        tabID: UUID, id: UUID, mayInterrupt: Bool = true, onAccepted: (() -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        guard let session = sessions[tabID],
              let instruction = session.pendingInstructions.first(where: { $0.queuedTurn?.id == id }),
              let turn = instruction.queuedTurn, let raw = instruction.localDraftText,
              canPromoteQueuedComposerMessage(turn, for: session),
              let target = makeComposerSubmitTarget(tabID: tabID, session: session),
              instruction.stopFence?.permitsStart(of: session) == true
        else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: raw
        )
        guard case let .claimed(claim) = claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false) else {
            return .blocked(message: "Another submission is already in progress.")
        }
        guard let index = session.pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }) else {
            releaseComposerSubmitClaim(claim)
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        // The claim owns the text and this hold keeps the files until the message is accepted or returned.
        if !turn.attachments.isEmpty { session.composerState.dispatchingFiles[id] = turn.attachments }
        session.pendingInstructions.remove(at: index)
        claim.cancellation.oweDraftRestoration(turn.restorationText(for: session, draft: raw))

        @MainActor func bindingIsCurrent() -> Bool {
            sessions[tabID] === session && instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        }
        var returnedToQueue = false
        // Reading tagged files suspends. The opening an automatic send started from may have closed.
        @MainActor func mayStillSend() -> Bool {
            guard !mayInterrupt, let links = runtimeSessionStore.linkExecution else { return true }
            switch links.inputRouting(for: session, hasImages: !turn.attachments.isEmpty).composer {
            case .codex, .start, .waitingInstruction: return true
            case .steer: if session.steersWithoutInterrupting { return true }
            case .followUp, .restartClaudeForImages: break
            }
            // A run that is ending has already taken its next message, so this one returns to the composer.
            guard session.runState.isActive, !session.terminalCommitInProgress else { return false }
            _ = claim.cancellation.takeOwedDraftForRecovery()
            let firstQueued = session.pendingInstructions.firstIndex { $0.queuedTurn != nil }
            session.pendingInstructions.insert(instruction, at: firstQueued ?? session.pendingInstructions.endIndex)
            returnedToQueue = true
            return false
        }
        @MainActor func finish(_ result: UserTurnSubmissionResult) {
            session.composerState.dispatchingFiles[id] = nil
            if returnedToQueue {
                releaseComposerSubmitClaim(claim)
                if bindingIsCurrent() { publishQueueChange(session) }
                return
            }
            // Releasing the claim schedules the next check, so hold the messages behind a refusal first.
            if case .blocked = result, bindingIsCurrent() { session.holdWaitingMessages() }
            releaseComposerSubmitClaim(claim)
            guard bindingIsCurrent() else { return }
            if case .blocked = result, !draftRuntime.recoverRetiringTurn(instruction, for: session) {
                draftRuntime.restoreRejectedSubmission(
                    session: session,
                    draftText: claim.cancellation.didRestoreDraft ? "" : turn.restorationText(for: session, draft: raw),
                    attachments: turn.attachments, taggedFiles: turn.tags,
                    workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration, message: "Queued message could not be sent"
                )
                if currentTabID == tabID { selectedWorkflow = session.selectedWorkflow }
            }
            publishQueueChange(session)
            if result == .submitted { onAccepted?() }
        }

        var scheduled = false
        let result = submitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: turn.displayText, attachmentsToSend: turn.attachments,
            taggedFilesToSend: turn.tags, activeWorkflow: turn.workflow, rawDraftText: raw, composerOrigin: .localComposer,
            restorationSelectedWorkflow: turn.workflow, restorationSelectedWorkflowMutationGeneration: turn.workflowGeneration,
            stopFence: instruction.stopFence, remoteInterviewFirst: false, providerSwitchClaim: claim, consumesComposerState: false,
            mayStillSend: mayStillSend,
            scheduledProviderSwitchSubmission: { task in
                scheduled = true
                Task { @MainActor in
                    let outcome = await task.value
                    finish(outcome)
                }
            }
        )
        if !scheduled { finish(result) }
        return result
    }
}
