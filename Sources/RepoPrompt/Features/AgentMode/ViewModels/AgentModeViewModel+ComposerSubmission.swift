import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    func enqueuePresentedComposerInput(
        _ attempt: AgentComposerSubmitAttempt, text: String, active: Bool, presentationStore: AgentComposerUIStore,
        waitingSequence: UInt64? = nil
    ) -> AgentComposerActions.Submission {
        let target = attempt.target
        if active, currentTabID != target.tabID {
            let rejection = AgentComposerSubmitClaimRejection.targetRejected(reason: "inactive_composer_tab")
            logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt)
            resyncAfterRejectedSubmitTarget(target)
            return .rejected(rejection)
        }
        // This Return can't be delivered now, so it goes to the queue first. If nothing has to wait anymore, it is sent.
        var queueing: AsyncStream<QueueComposerMessageResult>?
        if let waitingSequence {
            queueing = moveComposerInputToQueue(
                target, text: attempt.rawDraftSnapshot, acknowledgingThrough: waitingSequence, delivery: .steerWhenReady
            )
            guard queueing != nil else { return .rejected(.targetRejected(reason: "replaced_composer_draft")) }
        }
        let pending = AgentComposerPendingSubmission(
            id: attempt.id,
            sourceTabID: attempt.sourceTabID,
            destinationTabID: attempt.sourceTabID,
            text: attempt.rawDraftSnapshot
        )
        ui.composer.pendingSubmissions[attempt.id] = pending
        if presentationStore !== ui.composer { presentationStore.pendingSubmissions[attempt.id] = pending }
        let host = runtimeHost
        /// The editor gave its text away when it saw this submission accepted.
        @MainActor func returnText() async {
            await host.w25ReturnRejectedComposerInput(
                attempt.rawDraftSnapshot, tabID: target.tabID, sessionID: target.expectedSourceAgentSessionID,
                message: Self.staleComposerSubmitTargetMessage
            )
        }
        let task = Task<UserTurnSubmissionResult, Never> { @MainActor [weak self, queueing] in
            var outcome = QueueComposerMessageResult.notEligible
            if let queueing {
                for await result in queueing {
                    outcome = result
                }
            }
            guard let self else {
                presentationStore.pendingSubmissions[attempt.id] = nil
                if outcome == .notEligible {
                    await returnText()
                }
                return outcome == .queued ? .submitted : .blocked(message: "")
            }
            if outcome != .notEligible {
                if outcome == .queued {
                    recordManualComposerResult(.submitted, attemptID: attempt.id)
                }
                ui.composer.pendingSubmissions[attempt.id] = nil
                if presentationStore !== ui.composer {
                    presentationStore.pendingSubmissions[attempt.id] = nil
                }
                // A refusal has already returned the text, with its reason.
                return outcome == .queued ? .submitted : .blocked(message: "")
            }
            switch await claimComposerSubmitAttempt(
                attempt,
                requireActiveTabOwnership: active,
                awaitsExecutor: true
            ) {
            case let .claimed(claim):
                await host.w25CaptureSubmittedDraft(claim)
                let retainedTask = await host.w25RetainPresentedComposerInput(claim) { [weak self] in
                    guard let self else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
                    return await self.w25RunPresentedSubmission(
                        attemptID: attempt.id, text: text, claim: claim, active: active, presentationStore: presentationStore
                    )
                }
                return await retainedTask.value
            case .rejected:
                ui.composer.pendingSubmissions[attempt.id] = nil
                if presentationStore !== ui.composer {
                    presentationStore.pendingSubmissions[attempt.id] = nil
                }
                await returnText()
                return .blocked(message: "")
            }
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
