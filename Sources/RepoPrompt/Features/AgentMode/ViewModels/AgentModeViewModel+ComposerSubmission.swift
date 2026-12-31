import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    /// Takes the input at once, unless the result is a rejection. A later refusal returns the text to its chat.
    func enqueuePresentedComposerInput(
        _ attempt: AgentComposerSubmitAttempt, text: String, active: Bool, presentationStore: AgentComposerUIStore,
        acknowledgingThrough sequence: UInt64 = 0, waits: Bool = false
    ) -> AgentComposerActions.Submission {
        let target = attempt.target
        if active, currentTabID != target.tabID {
            let rejection = AgentComposerSubmitClaimRejection.targetRejected(reason: "inactive_composer_tab")
            logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt)
            resyncAfterRejectedSubmitTarget(target)
            return .rejected(rejection)
        }
        let host = runtimeHost
        guard sequence >= host.w25CachedDraftState(for: target.tabID).replacementSequence else {
            return .rejected(.targetRejected(reason: "replaced_composer_draft"))
        }
        let pending = AgentComposerPendingSubmission(
            id: attempt.id,
            sourceTabID: attempt.sourceTabID,
            destinationTabID: attempt.sourceTabID,
            text: attempt.rawDraftSnapshot
        )
        ui.composer.pendingSubmissions[attempt.id] = pending
        if presentationStore !== ui.composer { presentationStore.pendingSubmissions[attempt.id] = pending }
        // A pick that was just made may not have reached the chat yet.
        let waits = waits || providerSwitchPreparation?.tabID == target.tabID
        let queueAdmission = waits ? w25MakeQueueAdmission(for: target.tabID) : nil
        let presentationRejection = submitTargetRejectionReason(target, session: sessions[target.tabID])
        let activeWorkspaceID = workspaceManager?.activeWorkspaceID
        let foregroundCarrier = workspaceManager?.composeTab(with: target.tabID)
        let staleMessage = Self.staleComposerSubmitTargetMessage
        let execute: @Sendable (AgentComposerSubmitClaim) async -> UserTurnSubmissionResult = { [weak self] claim in
            guard let self else {
                _ = await host.w25FinishPresentedComposerSubmitAttempt(claim, result: .blocked(message: staleMessage))
                _ = await host.w25_releaseComposerSubmitClaim(claim)
                return .blocked(message: "")
            }
            return await w25RunPresentedSubmission(
                attemptID: attempt.id, text: text, claim: claim, active: active, presentationStore: presentationStore
            )
        }
        let (outcomes, continuation) = AsyncStream<AgentSessionRuntimeHost.W25ComposerSend>.makeStream()
        host.w25SetOptimisticDraft(.init(text: "", restorationSequence: sequence), for: target.tabID)
        host.w25EnqueueDraftOp { host in
            continuation.yield(host.w25SendComposerInput(
                attempt, acknowledgingThrough: sequence, queueAdmission: queueAdmission,
                presentationRejection: presentationRejection,
                foregroundDraftCarrierProvider: { workspaceID, tabID in
                    guard activeWorkspaceID == workspaceID, foregroundCarrier?.id == tabID else { return nil }
                    return foregroundCarrier
                },
                execute: execute
            ))
            continuation.finish()
        }
        let task = Task<UserTurnSubmissionResult, Never> { @MainActor [weak self] in
            var outcome = AgentSessionRuntimeHost.W25ComposerSend.refused(nil)
            for await result in outcomes {
                outcome = result
            }
            if case let .sending(submission, acceptedLog) = outcome {
                if let acceptedLog {
                    self?.logComposerSubmitClaimAccepted(acceptedLog)
                }
                return await submission.value
            }
            if case .queued = outcome {
                self?.recordManualComposerResult(.submitted, attemptID: attempt.id)
            }
            self?.ui.composer.pendingSubmissions[attempt.id] = nil
            if presentationStore !== self?.ui.composer {
                presentationStore.pendingSubmissions[attempt.id] = nil
            }
            guard case let .refused(rejection) = outcome else { return .submitted }
            if let self, let rejection {
                logRejectedSubmitTarget(
                    target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt
                )
                resyncAfterRejectedSubmitTarget(target)
            }
            return .blocked(message: "")
        }
        return .accepted(task)
    }

    private func w25RunPresentedSubmission(
        attemptID: UUID, text: String, claim: AgentComposerSubmitClaim, active: Bool, presentationStore: AgentComposerUIStore
    ) async -> UserTurnSubmissionResult {
        defer {
            if presentationStore !== ui.composer { presentationStore.pendingSubmissions[attemptID] = nil }
        }
        return await executePresentedComposerSubmitAttempt(
            text: text, claim: claim, createAndActivateSessionTab: active ? nil : { nil }
        )
    }

    /// Local UI handoff, distinct from eventual provider dispatch. The existing claim remains
    /// the only admission authority; the pending row is merely its visible projection.
    func claimComposerSubmitForImmediatePresentation(
        _ attempt: AgentComposerSubmitAttempt, requireActiveTabOwnership: Bool = true,
        presentationStore: AgentComposerUIStore? = nil
    ) async -> AgentComposerSubmitClaimResult {
        let result = await claimComposerSubmitAttempt(
            attempt, requireActiveTabOwnership: requireActiveTabOwnership, awaitsExecutor: true
        )
        guard case let .claimed(claim) = result else { return result }
        ui.composer.pendingSubmissions[attempt.id] = .init(
            id: attempt.id,
            sourceTabID: attempt.sourceTabID,
            destinationTabID: attempt.sourceTabID,
            text: attempt.rawDraftSnapshot
        )
        if let presentationStore, presentationStore !== ui.composer { presentationStore.pendingSubmissions[attempt.id] = ui.composer.pendingSubmissions[attempt.id] }
        // claim captured the exact original before this clear. Any later typing is a new draft.
        await runtimeHost.w25CaptureSubmittedDraft(claim)
        return result
    }

    /// Run synchronously at writer admission, before a queued provider can release its input.
    func recordManualComposerResult(_ result: UserTurnSubmissionResult, attemptID: UUID?) {
        guard let attemptID, let pending = ui.composer.pendingSubmissions[attemptID],
              let generation = pending.manualPresenceGeneration, pending.destinationTabID == pending.sourceTabID,
              let presence = WindowOperatorPresence.lookup(windowID: windowID), presence.viewModel === self,
              presence.target?.tabID == pending.sourceTabID else { return }
        presence.composerFinished(result, manualGeneration: generation)
    }

    func movePendingComposerSubmission(_ claim: AgentComposerSubmitClaim, to tabID: UUID) {
        movePendingComposerSubmission(id: claim.attempt.id, to: tabID)
    }

    func movePendingComposerSubmission(id: UUID, to tabID: UUID) {
        guard var pending = ui.composer.pendingSubmissions[id], pending.destinationTabID != tabID else { return }
        pending.destinationTabID = tabID
        ui.composer.pendingSubmissions[pending.id] = pending
    }

    func cancelPresentedComposerSubmission(id: UUID) {
        withdrawPresentedComposerSubmission(id: id, explicitCancellation: true)
    }

    /// A departing presenter relinquishes only its unpublished local submissions. An admitted
    /// attempt and programmatic submissions do not belong to the presenter's pending rows.
    func withdrawUnpublishedComposerSubmissionsForPresentationLoss() {
        for id in Array(ui.composer.pendingSubmissions.keys) {
            withdrawPresentedComposerSubmission(id: id, explicitCancellation: false)
        }
    }

    private func withdrawPresentedComposerSubmission(id: UUID, explicitCancellation: Bool) {
        guard let pending = ui.composer.pendingSubmissions[id] else { return }
        let host = runtimeHost
        let sourceTabID = pending.sourceTabID
        Task { @MainActor [weak self] in
            let withdrawn = await host.w25WithdrawPresentedComposerSubmissionCommand(
                id: id, sourceTabID: sourceTabID, explicitCancellation: explicitCancellation
            )
            guard withdrawn, let self, runtimeHost === host else { return }
            finishWithdrawnComposerSubmission(sourceTabID: sourceTabID, attemptID: id)
        }
    }

    /// Always finish a UI handoff even if the asynchronous execution rejects a stale claim.
    /// The restoration ledger composes rejected text above newer typing, including on inactive tabs.
    func executePresentedComposerSubmitAttempt(
        text: String, claim: AgentComposerSubmitClaim, createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        let result = await executeComposerSubmitAttempt(
            text: text, claim: claim, createAndActivateSessionTab: createAndActivateSessionTab
        )
        // The executor owns release. UI cleanup is not evidence of producer completion.
        let id = await runtimeHost.w25FinishPresentedComposerSubmitAttempt(claim, result: result)
        ui.composer.pendingSubmissions[id] = nil
        return result
    }

    func finishWithdrawnComposerSubmission(session: AgentTabSession, attemptID: UUID) {
        finishWithdrawnComposerSubmission(sourceTabID: session.tabID, attemptID: attemptID)
    }

    private func finishWithdrawnComposerSubmission(sourceTabID: UUID, attemptID: UUID) {
        guard let pending = ui.composer.pendingSubmissions[attemptID], pending.sourceTabID == sourceTabID else { return }
        ui.composer.pendingSubmissions[attemptID] = nil
    }
}
