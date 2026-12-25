import Foundation
import RepoPromptAgentRuntime

@MainActor
extension AgentModeViewModel {
    func enqueuePresentedComposerInput(
        _ attempt: AgentComposerSubmitAttempt, text: String, active: Bool, presentationStore: AgentComposerUIStore
    ) -> AgentComposerActions.Submission {
        switch claimComposerSubmitForImmediatePresentation(attempt, requireActiveTabOwnership: active, presentationStore: presentationStore) {
        case let .claimed(claim):
            .accepted(claim.scope.retainMessageEffect(for: claim.sourceSession) { [self] in
                defer {
                    if presentationStore !== ui.composer { presentationStore.pendingSubmissions[claim.attempt.id] = nil }
                }
                return await executePresentedComposerSubmitAttempt(
                    text: text, claim: claim, createAndActivateSessionTab: active ? nil : { nil }
                )
            })
        case let .rejected(rejection):
            .rejected(rejection)
        }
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
        claim.scope.submissions.captureSubmittedDraft(claim)
        return result
    }

    /// Run synchronously at writer admission, before a queued provider can release its input.
    func recordManualComposerResult(_ result: UserTurnSubmissionResult, claim: AgentComposerSubmitClaim?) {
        guard let claim, let pending = ui.composer.pendingSubmissions[claim.attempt.id],
              let generation = pending.manualPresenceGeneration, pending.destinationTabID == pending.sourceTabID,
              let presence = WindowOperatorPresence.lookup(windowID: windowID), presence.viewModel === self,
              presence.target?.tabID == pending.sourceTabID else { return }
        presence.composerFinished(result, manualGeneration: generation)
    }

    func movePendingComposerSubmission(_ claim: AgentComposerSubmitClaim, to tabID: UUID) {
        guard var pending = ui.composer.pendingSubmissions[claim.attempt.id], pending.destinationTabID != tabID else { return }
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
              let session = sessions[pending.sourceTabID],
              let attempt = session.activeComposerSubmitAttempt, attempt.id == id,
              let claim = composerSubmitRuntime.cleanupClaim(attempt: attempt, session: session) else { return }
        // Once a canonical writer is bound, navigation releases presentation only.
        if !explicitCancellation, claim.canonicalHost != nil,
           claim.attempt.target.route == .existingAgentSession || claim.sourceSession.isUnsentForegroundComposer
        {
            return
        }
        // This receipt restores the draft while an entered producer still owes its own finalizer.
        let withdrawn = if explicitCancellation {
            claim.cancellation.withdraw(on: session) || claim.cancellation.cancelPresentedInput(on: session)
        } else {
            claim.cancellation.withdrawForPresentationDeparture(on: session)
        }
        guard withdrawn else { return }
        finishWithdrawnComposerSubmission(session: session, attemptID: id)
    }

    /// Always finish a UI handoff even if the asynchronous execution rejects a stale claim.
    /// The restoration ledger composes rejected text above newer typing, including on inactive tabs.
    func executePresentedComposerSubmitAttempt(
        text: String, claim: AgentComposerSubmitClaim, createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        let result = await executeComposerSubmitAttempt(
            text: text, claim: claim, createAndActivateSessionTab: createAndActivateSessionTab
        )
        if case let .blocked(message) = result {
            claim.cancellation.restoreOwedDraftIfNeeded(message: message)
        } else if claim.cancellation.optimisticUserItemID == nil {
            // A control command has no row.
            claim.scope.submissions.endCopy(claim.cancellation)
        }
        // The executor owns release. UI cleanup is not evidence of producer completion.
        ui.composer.pendingSubmissions[claim.attempt.id] = nil
        return result
    }

    func finishWithdrawnComposerSubmission(session: AgentTabSession, attemptID: UUID) {
        guard let pending = ui.composer.pendingSubmissions[attemptID],
              pending.sourceTabID == session.tabID else { return }
        ui.composer.pendingSubmissions[attemptID] = nil
    }
}
