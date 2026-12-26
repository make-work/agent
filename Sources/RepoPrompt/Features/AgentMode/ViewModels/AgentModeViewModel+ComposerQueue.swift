import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime

extension AgentModeViewModel {
    typealias QueueComposerMessageResult = AgentSessionRuntimeHost.W25QueueResult

    private func w25MakeQueueAdmission(for tabID: UUID) -> AgentSessionRuntimeHost.W25QueueAdmission {
        let host = runtimeHost
        let uiDisabledReason = composerSubmitDisabledReason(tabID: tabID, snapshot: composerSessionSnapshot(for: tabID))
        let skillCatalog = skillCatalog
        let perfRecorder = perfRecorder
        let store = runtimeSessionStore
        let prepared = w25PreparedTurnBridge
        return .init(
            input: {
                host.w25ProviderInputRuntime {
                    store.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
                }
            },
            disabledReason: { _, session in
                if session.composerStartCancellation != nil { return nil }
                return uiDisabledReason ?? session.operationAdmissionFailureMessage
            },
            publishWorkflow: { [weak self] tabID, workflow in
                Task { @MainActor [weak self] in
                    self?.publishQueueWorkflow(tabID: tabID, workflow: workflow)
                }
            },
            makeTarget: { [weak host] tabID, session in
                host?.scope.linkExecution?.makeComposerSubmitTarget(tabID: tabID, session: session)
            },
            claim: { [weak host] attempt in
                guard let host else { return .rejected(.targetRejected(reason: "host_deallocated")) }
                return host.scope.submissions.claim(attempt)
            },
            prepared: prepared,
            staleMessage: Self.staleComposerSubmitTargetMessage
        )
    }

    private func publishQueueWorkflow(tabID: UUID, workflow: AgentWorkflowDefinition?) {
        if currentTabID == tabID { selectedWorkflow = workflow }
    }

    /// Moves the composer's input into one queue entry. This takes its turn in the draft order: every edit made
    /// until now belongs to the message, every later one to the next draft. A refusal returns the text.
    /// Nil moves nothing, because the editor shows a chat that this tab no longer has.
    func moveComposerInputToQueue(
        _ target: AgentComposerSubmitTarget, text: String, acknowledgingThrough sequence: UInt64,
        delivery: AgentQueuedComposerTurn.Delivery
    ) -> AsyncStream<QueueComposerMessageResult>? {
        let host = runtimeHost
        let tabID = target.tabID
        let sessionID = target.expectedSourceAgentSessionID
        guard sequence >= host.w25CachedDraftState(for: tabID).replacementSequence else { return nil }
        let admission = w25MakeQueueAdmission(for: tabID)
        let (results, continuation) = AsyncStream<QueueComposerMessageResult>.makeStream()
        storeDraftText(for: tabID, text, acknowledgingThrough: sequence)
        host.w25EnqueueDraftOp { host in
            continuation.yield(host.w25QueueComposerInput(
                tabID: tabID, sessionID: sessionID, text: text, acknowledgingThrough: sequence,
                delivery: delivery, admission: admission
            ))
            continuation.finish()
        }
        storeDraftText(for: tabID, "", acknowledgingThrough: sequence)
        return results
    }

    @discardableResult
    func enqueueComposerMessage(
        tabID: UUID, rawDraftSnapshot: String? = nil, delivery: AgentQueuedComposerTurn.Delivery = .afterTurn
    ) async -> QueueComposerMessageResult {
        await w25_drainPendingDraftWrites()
        let host = runtimeHost
        let admission = w25MakeQueueAdmission(for: tabID)
        return await host.w25EnqueueComposerMessage(
            tabID: tabID,
            rawDraftSnapshot: rawDraftSnapshot,
            delivery: delivery,
            admission: admission
        )
    }

    func sendReadyMessages(tabID: UUID, mayInterrupt: Bool) {
        let host = runtimeHost
        let admission = w25MakeQueueAdmission(for: tabID)
        Task { @AgentSessionActor in
            host.w25SendReadyMessages(tabID: tabID, mayInterrupt: mayInterrupt, admission: admission)
        }
    }

    @discardableResult
    func cancelQueuedComposerMessage(tabID: UUID, id: UUID) async -> Bool {
        let host = runtimeHost
        return await host.w25CancelQueuedComposerMessage(tabID: tabID, id: id) { [weak self] tabID, workflow in
            Task { @MainActor [weak self] in
                self?.publishQueueWorkflow(tabID: tabID, workflow: workflow)
            }
        }
    }

    func promoteQueuedComposerMessageToSteer(
        tabID: UUID, id: UUID, mayInterrupt: Bool = true, onAccepted: (@AgentSessionActor () -> Void)? = nil
    ) async -> UserTurnSubmissionResult {
        let host = runtimeHost
        let admission = w25MakeQueueAdmission(for: tabID)
        return await host.w25PromoteQueuedComposerMessageToSteer(
            tabID: tabID, id: id, mayInterrupt: mayInterrupt, admission: admission, onAccepted: onAccepted
        )
    }
}
