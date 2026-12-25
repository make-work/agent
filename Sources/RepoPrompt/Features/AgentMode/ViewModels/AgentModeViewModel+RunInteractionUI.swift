import Foundation

/// Immutable value snapshot of live session identity/sequence fields read by run-interaction UI.
/// Ready to be supplied directly by `AgentSessionDirectory`.
struct AgentRunInteractionSessionSnapshot: Equatable {
    let activeRunID: UUID?
    let activeAgentSessionID: UUID?
    let activeRunAttemptID: UUID?
    let latestUserSequenceIndex: Int?
}

@MainActor
extension AgentModeViewModel {
    func runInteractionSessionSnapshot(for tabID: UUID?) -> AgentRunInteractionSessionSnapshot? {
        guard let session = tabID.flatMap({ sessions[$0] }) else { return nil }
        return AgentRunInteractionSessionSnapshot(
            activeRunID: session.runID,
            activeAgentSessionID: session.activeAgentSessionID,
            activeRunAttemptID: session.activeRunAttemptID,
            latestUserSequenceIndex: session.items.last(where: { $0.kind == .user })?.sequenceIndex
        )
    }

    func makeRunInteractionUISnapshot() -> AgentRunInteractionUISnapshot {
        makeRunInteractionUISnapshot(sessionSnapshot: runInteractionSessionSnapshot(for: currentTabID))
    }

    func makeRunInteractionUISnapshot(
        sessionSnapshot: AgentRunInteractionSessionSnapshot?
    ) -> AgentRunInteractionUISnapshot {
        let tabID = currentTabID
        return AgentRunInteractionUISnapshot(
            currentTabID: tabID,
            runState: runState,
            runningStatusText: runningStatusText,
            activeAgentRunStartedAt: activeAgentRunStartedAt,
            waitingPrompt: waitingPrompt,
            pendingAskUser: pendingAskUser(for: tabID),
            pendingUserInputRequest: pendingUserInputRequest(for: tabID),
            pendingApproval: pendingApproval(for: tabID),
            pendingCodexHookReview: pendingCodexHookReview(for: tabID),
            pendingPermissionsRequest: pendingPermissionsRequest(for: tabID),
            pendingMCPElicitationRequest: pendingMCPElicitationRequest(for: tabID),
            pendingApplyEditsReview: pendingApplyEditsReview(for: tabID),
            pendingWorktreeMergeReview: pendingWorktreeMergeReview(for: tabID),
            activeWorktreeMergeConflict: activeWorktreeMergeConflictOperation(for: tabID),
            activeRunID: sessionSnapshot?.activeRunID,
            activeAgentSessionID: sessionSnapshot?.activeAgentSessionID,
            activeRunAttemptID: sessionSnapshot?.activeRunAttemptID,
            latestUserSequenceIndex: sessionSnapshot?.latestUserSequenceIndex,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw
        )
    }

    /// Whether activating `tabID` should focus its pending question instead of the composer.
    func hasPendingQuestionForFocus(tabID: UUID) -> Bool {
        let snapshot = makeRunInteractionUISnapshot()
        return snapshot.currentTabID == tabID && snapshot.pendingQuestionFocusKey != nil
    }

    func syncRunInteractionUIState() {
        #if DEBUG
            test_syncRunInteractionCallCount += 1
        #endif
        ui.runInteraction.update(makeRunInteractionUISnapshot())
    }
}
