import Foundation

/// Immutable value snapshot of live session identity/sequence fields read by run-interaction UI.
/// Ready to be supplied directly by `AgentSessionDirectory`.
struct AgentRunInteractionSessionSnapshot: Equatable, Sendable {
    let activeRunID: UUID?
    let activeAgentSessionID: UUID?
    let activeRunAttemptID: UUID?
    let latestUserSequenceIndex: Int?
}

@MainActor
extension AgentModeViewModel {
    func runInteractionSessionSnapshot(for tabID: UUID?) -> AgentRunInteractionSessionSnapshot? {
        guard let snapshot = tabID.flatMap({ w25_tabSessionSnapshotsByTabID[$0] }) else { return nil }
        return AgentRunInteractionSessionSnapshot(
            activeRunID: snapshot.activeRunID,
            activeAgentSessionID: snapshot.activeAgentSessionID,
            activeRunAttemptID: snapshot.activeRunAttemptID,
            latestUserSequenceIndex: snapshot.latestUserSequenceIndex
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
        guard snapshot.currentTabID == tabID else { return false }
        if snapshot.pendingQuestionFocusKey != nil { return true }
        return sessions[tabID]?.liveProjectionMirror()?.hasPendingQuestionForFocus == true
    }

    func syncRunInteractionUIState() {
        #if DEBUG
            test_syncRunInteractionCallCount += 1
        #endif
        ui.runInteraction.update(makeRunInteractionUISnapshot())
    }
}
