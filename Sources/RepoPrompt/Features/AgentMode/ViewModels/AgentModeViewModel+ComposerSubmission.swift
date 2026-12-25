import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    func enqueuePresentedComposerInput(
        _ attempt: AgentComposerSubmitAttempt, text: String, active: Bool, presentationStore: AgentComposerUIStore
    ) -> AgentComposerActions.Submission {
        switch claimComposerSubmitForImmediatePresentation(attempt, requireActiveTabOwnership: active, presentationStore: presentationStore) {
        case let .claimed(claim):
            .accepted(runtimeHost.w25RetainPresentedComposerInput(claim) { [self] in
                await w25RunPresentedSubmission(
                    attemptID: attempt.id, text: text, claim: claim, active: active, presentationStore: presentationStore
                )
            })
        case let .rejected(rejection):
            .rejected(rejection)
        }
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
    ) -> AgentComposerSubmitClaimResult {
        let result = claimComposerSubmitAttempt(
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
        runtimeHost.w25CaptureSubmittedDraft(claim)
        return result
    }

    /// Run synchronously at writer admission, before a queued provider can release its input.
    func recordManualComposerResult(_ result: UserTurnSubmissionResult, claim: AgentComposerSubmitClaim?) {
        guard let claim, let pending = ui.composer.pendingSubmissions[runtimeHost.w25ComposerAttemptID(claim)],
              let generation = pending.manualPresenceGeneration, pending.destinationTabID == pending.sourceTabID,
              let presence = WindowOperatorPresence.lookup(windowID: windowID), presence.viewModel === self,
              presence.target?.tabID == pending.sourceTabID else { return }
        presence.composerFinished(result, manualGeneration: generation)
    }

    func movePendingComposerSubmission(_ claim: AgentComposerSubmitClaim, to tabID: UUID) {
        movePendingComposerSubmission(id: runtimeHost.w25ComposerAttemptID(claim), to: tabID)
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
        guard let pending = ui.composer.pendingSubmissions[id],
              runtimeHost.w25WithdrawPresentedComposerSubmission(
                  id: id, sourceTabID: pending.sourceTabID, explicitCancellation: explicitCancellation
              ) else { return }
        finishWithdrawnComposerSubmission(sourceTabID: pending.sourceTabID, attemptID: id)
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
        finishWithdrawnComposerSubmission(sourceTabID: runtimeHost.w25ComposerSourceTabID(session), attemptID: attemptID)
    }

    private func finishWithdrawnComposerSubmission(sourceTabID: UUID, attemptID: UUID) {
        guard let pending = ui.composer.pendingSubmissions[attemptID], pending.sourceTabID == sourceTabID else { return }
        ui.composer.pendingSubmissions[attemptID] = nil
    }
}
