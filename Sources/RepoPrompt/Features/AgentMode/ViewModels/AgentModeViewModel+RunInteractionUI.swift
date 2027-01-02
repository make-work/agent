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
        let live = tabID.flatMap { sessions[$0]?.liveProjectionMirror() }
        return AgentRunInteractionUISnapshot(
            currentTabID: tabID,
            runState: runState,
            runningStatusText: runningStatusText,
            oracleRunsWhileIdle: !runState.isActive && composerOracleBackgroundCancelTarget(tabID: tabID) != nil,
            activeAgentRunStartedAt: activeAgentRunStartedAt,
            waitingPrompt: waitingPrompt,
            pendingAskUser: live.map(\.pendingAskUser) ?? pendingAskUser(for: tabID),
            pendingUserInputRequest: live.map(\.pendingUserInputRequest) ?? pendingUserInputRequest(for: tabID),
            pendingApproval: pendingApproval(for: tabID),
            pendingCodexHookReview: pendingCodexHookReview(for: tabID),
            pendingPermissionsRequest: pendingPermissionsRequest(for: tabID),
            pendingMCPElicitationRequest: live.map(\.pendingMCPElicitationRequest) ?? pendingMCPElicitationRequest(for: tabID),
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

    func syncRunInteractionUIState() {
        #if DEBUG
            test_syncRunInteractionCallCount += 1
        #endif
        ui.runInteraction.update(makeRunInteractionUISnapshot())
    }
}
