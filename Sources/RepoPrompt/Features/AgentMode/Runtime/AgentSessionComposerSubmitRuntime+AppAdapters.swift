import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

@AgentSessionActor
extension AgentSessionComposerSubmitClaim {
    func retainPeerInput(_ peerInput: (any AgentPeerComposerInput)?) {
        cancellation.peerInput = peerInput
        scope.submissions.keepCopy(self)
    }

    func captureModelSelection(_ selection: AgentComposerModelSelection) {
        cancellation.modelAtSend = selection
    }

    var foregroundDraftCarrier: ComposeTabState? {
        foregroundDraftCarrierStorage as? ComposeTabState
    }

    var canonicalHost: AgentSessionRuntimeHost? {
        guard let host = scope.executableHost, host.workspaceActivation != nil else { return nil }
        return host
    }
}

@AgentSessionActor
extension AgentSessionComposerSubmitRuntime {
    static func beginInitialWorktreePreparation(for session: AgentTabSession) {
        session.isPreparingInitialWorktree = true
    }

    static func endInitialWorktreePreparation(for session: AgentTabSession) {
        session.isPreparingInitialWorktree = false
    }

    static func consumeInitialStartLocation(for session: AgentTabSession) {
        session.pendingInitialStartLocation = .local
    }

    static func applyFirstSendSettings(_ model: AgentComposerModelSelection, autoEditEnabled: Bool, to session: AgentTabSession) {
        session.apply(model)
        session.autoEditEnabled = autoEditEnabled
    }

    static func consumeStagedComposerInput(for session: AgentTabSession) {
        session.selectedWorkflow = nil
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
    }

    static func consumeStagedComposerInput(
        for session: AgentTabSession, attachments: [AgentFileAttachment], tags: [AgentTaggedFileAttachment], clearWorkflow: Bool
    ) {
        if clearWorkflow { session.selectedWorkflow = nil }
        let imageIDs = Set(attachments.map(\.id))
        let fileIDs = Set(tags.map(\.id))
        session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
        session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
    }

    static func beginComputerUseRevocation(for session: AgentTabSession) -> @AgentSessionActor () -> Void {
        session.codexController?.revokeComputerUseAutoApproval()
        return session.holdCodexComputerUseAdmission()
    }

    static func recordComputerUseRevocation(for session: AgentTabSession) {
        session.appendItem(.system("Computer Use is off for this chat.", sequenceIndex: session.nextSequenceIndex))
    }

    static func authorizeCodexInput(_ attemptID: UUID, for session: AgentTabSession) {
        session.codexSteerAckTracker.authorizeDispatch(attemptID: attemptID)
    }

    static func awaitCodexInputResult(_ attemptID: UUID, for session: AgentTabSession) async -> CodexSteerAckTracker.TerminalState {
        await session.codexSteerAckTracker.awaitTerminalState(attemptID: attemptID)
    }

    static func captureStartFence(for session: AgentTabSession, cancellation: AgentComposerStartCancellation?) -> AgentRunStartStopFence {
        cancellation?.pendingStartFence(for: session) ?? AgentRunStartStopFence(session: session)
    }

    static func awaitCodexInputAuthorization(_ attemptID: UUID, for session: AgentTabSession) async -> Bool {
        await session.codexSteerAckTracker.awaitDispatchAuthorization(attemptID: attemptID)
    }

    static func resolveCodexInput(_ attemptID: UUID, state: CodexSteerAckTracker.TerminalState, for session: AgentTabSession) {
        session.codexSteerAckTracker.resolve(attemptID: attemptID, state: state)
    }

    static func cancelCodexInput(_ attemptID: UUID, for session: AgentTabSession) {
        session.codexSteerAckTracker.cancel(attemptID: attemptID)
    }

    static func beginCodexInput(for session: AgentTabSession) -> UUID {
        session.codexSteerAckTracker.beginAttempt()
    }

    static func withdrawOptimisticCodexInput(
        for session: AgentTabSession, itemID: UUID, scope: AgentSessionRuntimeStore.Scope, didWithdraw: () -> Void
    ) {
        guard let membership = scope.membership(of: session),
              let index = session.items.firstIndex(where: { $0.id == itemID }) else { return }
        session.retireRequestTurn(itemID)
        _ = session.removeItem(at: index)
        didWithdraw()
        guard membership.isCurrent else { return }
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        if membership.isCurrent { scope.persistence.scheduleSave(for: session) }
    }

    static func detachMCPControlState(for session: AgentTabSession, permissionReset: () -> Void) -> AgentMCPControlContext? {
        session.mcpControlActivationGeneration &+= 1
        let context = session.mcpControlContext
        session.permissionProfile = .userConfigured
        permissionReset()
        session.mcpStateObservationCancellable?.cancel()
        session.mcpStateObservationCancellable = nil
        // The provider-permission listener belongs to the live target, not MCP control.
        session.mcpControlCleanupTask?.cancel()
        session.mcpControlCleanupTask = nil
        session.mcpFollowUpRunPending = false
        return context
    }

    static func assignSpawnParent(_ parentID: UUID, to session: AgentTabSession) {
        session.parentSessionID = parentID
    }

    static func inheritWorktreeBindings(from parent: AgentTabSession, to session: AgentTabSession) {
        session.worktreeBindings = parent.worktreeBindings
        session.isDirty = true
    }

    static func refreshMCPPermissionProfile(_ profile: AgentProviderPermissionProfile, for session: AgentTabSession) -> Bool {
        guard session.permissionProfile != profile else { return false }
        session.permissionProfile = profile
        return true
    }

    static func withMCPWorkflow<T>(
        _ workflow: AgentWorkflowDefinition?, for session: AgentTabSession, operation: () throws -> T
    ) rethrows -> T {
        let previous = session.selectedWorkflow
        session.selectedWorkflow = workflow
        defer { session.selectedWorkflow = previous }
        return try operation()
    }

    static func beginMCPInstructionDispatch(for session: AgentTabSession) {
        session.isMCPInstructionDispatchInProgress = true
    }

    static func finishMCPInstructionDispatch(for session: AgentTabSession) {
        session.isMCPInstructionDispatchInProgress = false
    }

    static func recordOverseerCreator(_ id: UUID, for session: AgentTabSession) {
        session.createdByOverseerSessionID = id
    }

    static func recordSubagentOwner(_ id: UUID?, for session: AgentTabSession) {
        session.ownedSubagentOf = id
    }

    static func retireUnpublishedCreation(_ session: AgentTabSession) {
        session.saveDebounceTask?.cancel()
        session.saveDebounceTask = nil
        session.cancelEphemeralRuntimeState()
    }

    static func detachProvisionalTarget(_ session: AgentTabSession) {
        session.cancelEphemeralRuntimeState()
        session.derivedTranscriptRefreshGeneration &+= 1
        session.derivedTranscriptRefreshTask?.cancel()
        session.derivedTranscriptRefreshTask = nil
        session.pendingDerivedTranscriptRefreshReason = nil
    }

    struct ModelParameterRollback {
        struct Change {
            let previousSelection: ACPModelParameterSelection?
            let stagedSelection: ACPModelParameterSelection
            let selectionRevision: UInt64
        }

        let session: AgentTabSession
        let sessionID: UUID?
        let persistentBinding: AgentPersistentSessionBindingIdentity?
        let changes: [Change]
    }

    static func stageModelParameters(
        _ selections: [ACPModelParameterSelection], for session: AgentTabSession, store: () throws -> Void
    ) rethrows -> ModelParameterRollback {
        let previousSelections = session.acpModelParameterSelections
        try store()
        let previousByIdentity = previousSelections.reduce(into: [ACPModelParameterIdentity: ACPModelParameterSelection]()) {
            $0[$1.identity] = $1
        }
        let stagedByIdentity = session.acpModelParameterSelections.reduce(into: [ACPModelParameterIdentity: ACPModelParameterSelection]()) {
            $0[$1.identity] = $1
        }
        let changes: [ModelParameterRollback.Change] = ACPModelParameterSelection.normalized(selections).compactMap { selection in
            guard let stagedSelection = stagedByIdentity[selection.identity],
                  previousByIdentity[selection.identity] != stagedSelection else { return nil }
            return .init(
                previousSelection: previousByIdentity[selection.identity],
                stagedSelection: stagedSelection,
                selectionRevision: session.acpModelParameterSelectionRevision(for: selection.identity)
            )
        }
        return .init(
            session: session,
            sessionID: session.activeAgentSessionID,
            persistentBinding: session.persistentSessionBindingIdentity,
            changes: changes
        )
    }

    static func rollbackModelParameters(_ rollback: ModelParameterRollback, for session: AgentTabSession) -> Bool {
        guard session === rollback.session, session.activeAgentSessionID == rollback.sessionID,
              session.persistentSessionBindingIdentity == rollback.persistentBinding else { return false }
        var restored = ACPModelParameterSelection.normalized(session.acpModelParameterSelections)
        var didRestore = false
        for change in rollback.changes {
            guard session.acpModelParameterSelectionRevision(for: change.stagedSelection.identity) == change.selectionRevision,
                  let index = restored.firstIndex(where: { $0.identity == change.stagedSelection.identity }),
                  restored[index] == change.stagedSelection else { continue }
            if let previous = change.previousSelection { restored[index] = previous }
            else { restored.remove(at: index) }
            didRestore = true
        }
        guard didRestore else { return false }
        session.acpModelParameterSelections = ACPModelParameterSelection.normalized(restored)
        session.isDirty = true
        return true
    }

    static func storeModelParameters(
        _ selections: [ACPModelParameterSelection], for session: AgentTabSession, agent: AgentProviderKind, model: String
    ) throws -> Bool {
        guard !session.runState.isActive else {
            throw MCPError.invalidParams("Cannot change model settings while this session is actively running.")
        }
        try AgentSessionRuntimeHost.validateMCPModelParameters(selectedAgent: agent, selectedModelRaw: model, parameters: selections)
        return session.storeMCPModelParameters(selections)
    }

    func claim(
        _ attempt: AgentComposerSubmitAttempt,
        command suppliedCommand: AgentSessionRuntimeStore.Command? = nil,
        presentationRejection: String? = nil,
        foregroundDraftCarrier: ComposeTabState?,
        publishesPresentation: Bool = true,
        awaitsExecutor: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) -> AgentSessionComposerSubmitClaimResult {
        claim(
            attempt,
            command: suppliedCommand,
            presentationRejection: presentationRejection,
            foregroundDraftCarrierStorage: foregroundDraftCarrier,
            publishesPresentation: publishesPresentation,
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
    }
}
