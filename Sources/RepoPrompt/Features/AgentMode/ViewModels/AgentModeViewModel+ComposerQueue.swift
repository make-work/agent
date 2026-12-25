import Foundation
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    typealias QueueComposerMessageResult = AgentSessionRuntimeHost.W25QueueResult

    private var w25QueueAdmission: AgentSessionRuntimeHost.W25QueueAdmission {
        _ = persistenceRuntime
        return .init(
            input: { [self] in providerInputRuntime },
            disabledReason: { [self] in composerSubmitDisabledReason(tabID: $0, session: $1) },
            publishWorkflow: { [weak self] in self?.publishQueueWorkflow(tabID: $0, workflow: $1) },
            makeTarget: { [self] in makeComposerSubmitTarget(tabID: $0, session: $1) },
            claim: { [self] in claimComposerSubmitAttempt($0, requireActiveTabOwnership: false) },
            prepared: w25PreparedTurnBridge,
            staleMessage: Self.staleComposerSubmitTargetMessage
        )
    }

    private func publishQueueWorkflow(tabID: UUID, workflow: AgentWorkflowDefinition?) {
        if currentTabID == tabID { selectedWorkflow = workflow }
    }

    func canQueueComposerMessage(for session: TabSession) -> Bool {
        runtimeHost.w25CanQueueComposerMessage(for: session)
    }

    func returnMustWait(for session: TabSession) -> Bool {
        runtimeHost.w25ReturnMustWait(for: session)
    }

    func canPromoteQueuedComposerMessage(_ turn: AgentQueuedComposerTurn, for session: TabSession) -> Bool {
        runtimeHost.w25CanPromoteQueuedComposerMessage(turn, for: session)
    }

    @discardableResult
    func enqueueComposerMessage(
        tabID: UUID, rawDraftSnapshot: String? = nil, delivery: AgentQueuedComposerTurn.Delivery = .afterTurn
    ) -> QueueComposerMessageResult {
        runtimeHost.w25EnqueueComposerMessage(tabID: tabID, rawDraftSnapshot: rawDraftSnapshot, delivery: delivery, admission: w25QueueAdmission)
    }

    func sendReadyMessages(in session: TabSession, mayInterrupt: Bool) {
        runtimeHost.w25SendReadyMessages(in: session, mayInterrupt: mayInterrupt, admission: w25QueueAdmission)
    }

    @discardableResult
    func cancelQueuedComposerMessage(tabID: UUID, id: UUID) -> Bool {
        runtimeHost.w25CancelQueuedComposerMessage(tabID: tabID, id: id, publishWorkflow: publishQueueWorkflow)
    }

    func promoteQueuedComposerMessageToSteer(
        tabID: UUID, id: UUID, mayInterrupt: Bool = true, onAccepted: (() -> Void)? = nil
    ) -> UserTurnSubmissionResult {
        runtimeHost.w25PromoteQueuedComposerMessageToSteer(
            tabID: tabID, id: id, mayInterrupt: mayInterrupt, admission: w25QueueAdmission, onAccepted: onAccepted
        )
    }
}
