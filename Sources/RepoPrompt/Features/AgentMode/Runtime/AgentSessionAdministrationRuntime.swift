import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

/// Commands over the canonical session writer. Composition supplies the existing destination
/// creation owner, not a window/session selector. The runtime never manufactures a writer.
@AgentSessionActor
final class AgentSessionAdministrationRuntime {
    struct ForkRequest {
        let source: AgentTabSession
        let cutoff: UUID
        let workspaceID: UUID
        let isStillAuthorized: @AgentSessionActor () -> Bool
    }

    /// Captured at the destination creation owner's configured durable-save boundary. Completion
    /// never rediscovers a tab's later occupant after an await.
    struct ForkReceipt {
        let identity: AgentSessionRuntimeStore.WriterIdentity
    }

    /// A committed-but-incomplete destination must throw SessionAdminPartialForkError unchanged.
    typealias PrepareForkDestination = @AgentSessionActor (ForkRequest) async throws -> ForkReceipt

    private weak var scope: AgentSessionRuntimeStore.Scope?
    var prepareForkDestination: PrepareForkDestination?

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    func fork(
        command: AgentSessionRuntimeStore.Command,
        upToItemID: UUID?,
        isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async throws -> UUID {
        guard command.writer.scope === scope, command.isCurrent else {
            throw SessionAdminHostError.sessionUnavailable
        }
        guard isStillAuthorized(), !Task.isCancelled else { throw SessionAdminHostError.authorityEnded }
        let source = command.writer.session
        guard let cutoff = upToItemID ?? source.items.last?.id else {
            throw SessionAdminHostError.invalid("The target session has no transcript to fork.")
        }
        guard let prepareForkDestination else { throw SessionAdminHostError.sessionUnavailable }
        let receipt = try await prepareForkDestination(.init(
            source: source, cutoff: cutoff, workspaceID: command.identity.workspaceID,
            isStillAuthorized: { command.isCurrent && isStillAuthorized() && !Task.isCancelled }
        ))
        // The destination creation owner, not source authority, decides completion after the tab
        // commit. Late source revocation/cancellation cannot discard a durably configured fork.
        guard receipt.identity.scopeID == command.identity.scopeID,
              receipt.identity.workspaceID == command.identity.workspaceID,
              receipt.identity.sessionID != command.identity.sessionID
        else {
            throw SessionAdminPartialForkError(
                sessionID: receipt.identity.sessionID, code: "target_changed",
                detail: "The fork was saved, but its acknowledged destination does not match the requested workspace. Inspect it before retrying."
            )
        }
        return receipt.identity.sessionID
    }

    // MARK: - Claude Effort & Model Configuration

    enum ClaudeEffortUpdateResult {
        case applied(AgentTabSession)
        case unsupported
        case notClaudeSession
    }

    func setClaudeEffortLevel(
        _ level: ClaudeCodeEffortLevel,
        tabID: UUID,
        providerBindingService: AgentModeProviderBindingService,
        claudeCoordinator: ClaudeAgentModeCoordinator
    ) -> ClaudeEffortUpdateResult {
        guard let session = scope?.sessions[tabID], session.selectedAgent.usesClaudeTooling else {
            return .notClaudeSession
        }
        guard AgentModelCatalog.supportedClaudeEfforts(
            forSelectedModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        ).contains(level) else { return .unsupported }
        session.selectedClaudeEffortRaw = level.rawValue
        providerBindingService.setClaudeEffortLevel(
            level,
            forModelRaw: session.selectedModelRaw,
            agentKind: session.selectedAgent
        )
        if session.isMCPOriginated {
            session.selectedReasoningEffortRaw = level.rawValue
        }
        session.isDirty = true
        scope?.persistence.scheduleSave(for: session)
        claudeCoordinator.scheduleApplyCurrentClaudeModelAndEffortIfPossible(
            for: session,
            reason: "claude_effort_changed"
        )
        return .applied(session)
    }

    func restoreClaudeEffort(
        from persisted: AgentSession,
        to session: AgentTabSession,
        claudeCoordinator: ClaudeAgentModeCoordinator
    ) {
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? persisted.agentReasoningEffort : nil
        if session.selectedAgent.usesClaudeTooling {
            _ = claudeCoordinator.currentClaudeEffortLevel(for: session)
        }
    }

    func selectACPModelParameter(
        _ target: ACPModelParameterSelection,
        tabID: UUID,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        isMCPControlled: Bool,
        workspacePath: String?,
        openCodeParameters: OpenCodeACPModelParameterSnapshot?
    ) -> Bool {
        guard let providerID = selectedAgent.acpProviderID,
              providerID == target.providerID,
              let session = scope?.sessions[tabID],
              !session.runState.isActive,
              !isMCPControlled
        else { return false }

        guard let parameterSet = ACPModelParameterResolver.parameterSet(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            workspacePath: workspacePath,
            openCodeParameters: openCodeParameters
        )
        else { return false }
        guard ACPModelParameterIdentity.canonicalBaseModelRaw(target.baseModelRaw, providerID: providerID)
            == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: providerID)
        else { return false }
        guard let definition = parameterSet.definition(configID: target.configID),
              let choice = definition.choice(matching: target.valueRaw)
        else { return false }

        let selection = ACPModelParameterSelection(
            providerID: providerID,
            baseModelRaw: parameterSet.baseModelRaw,
            kind: definition.kind,
            configID: definition.configID,
            valueRaw: choice.rawValue
        )
        session.recordAcceptedACPModelParameterWrite([selection])
        let updatedSelections = ACPModelParameterSelection.normalized(
            session.acpModelParameterSelections + [selection]
        )
        guard updatedSelections != session.acpModelParameterSelections else { return false }
        session.acpModelParameterSelections = updatedSelections
        session.isDirty = true
        scope?.persistence.scheduleSave(for: session)
        return true
    }

    struct ClearCursorModelParameterResult: Equatable {
        let clearedModel: String?
    }

    func clearCursorModelParameter(
        _ identity: ACPModelParameterIdentity,
        tabID: UUID,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        isMCPControlled: Bool
    ) -> ClearCursorModelParameterResult? {
        guard selectedAgent == .cursor, identity.providerID == .cursor,
              identity.canonicalBaseModelRaw == ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: .cursor),
              let session = scope?.sessions[tabID], !session.runState.isActive,
              !isMCPControlled
        else { return nil }
        var clearedModel: String?
        if let specifier = try? CursorAIModelCatalog.ModelSpecifier(raw: selectedModelRaw), !specifier.overrides.isEmpty,
           let definition = ACPModelParameterResolver.parameterSet(providerID: .cursor, selectedModelRaw: selectedModelRaw)?.definition(kind: identity.kind)
        {
            clearedModel = specifier.replacing(configID: definition.configID, valueRaw: nil)
        }
        session.recordAcceptedACPModelParameterWrite(
            ACPModelParameterResolver.effectiveSelections(
                providerID: .cursor,
                selectedModelRaw: selectedModelRaw,
                persistedSelections: session.acpModelParameterSelections
            ).filter { $0.identity == identity }
        )
        let updated = session.acpModelParameterSelections.filter { $0.identity != identity }
        guard updated != session.acpModelParameterSelections || (clearedModel != nil && clearedModel != selectedModelRaw) else {
            return nil
        }
        if let clearedModel {
            session.selectedModelRaw = clearedModel
        }
        session.acpModelParameterSelections = updated
        session.isDirty = true
        scope?.persistence.scheduleSave(for: session)
        return ClearCursorModelParameterResult(clearedModel: clearedModel)
    }

    func canNormalizeProviderAvailability(forTabID tabID: UUID?) -> Bool {
        guard let tabID, let session = scope?.sessions[tabID] else { return true }
        return !session.runState.isActive && !session.isProviderSelectionLocked && !session.computerUseBlocksProviderSwitch
    }

    func applyProviderAvailabilityNormalization(
        tabID: UUID?,
        agent: AgentProviderKind,
        modelRaw: String,
        codexCoordinator: CodexAgentModeCoordinator
    ) {
        guard let tabID, let session = scope?.sessions[tabID] else { return }
        guard !session.computerUseBlocksProviderSwitch,
              codexCoordinator.codexControllerRetirementTaskByTabID[session.tabID]?.includesComputerUse != true else { return }
        session.selectedAgent = agent
        session.selectedModelRaw = modelRaw
        codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: false)
        scope?.persistence.scheduleSave(for: session)
    }

    func adoptDiscoveredACPPreferredModel(
        tabID: UUID?,
        agent: AgentProviderKind,
        preferredModelRaw: String,
        codexCoordinator: CodexAgentModeCoordinator
    ) {
        guard let tabID, let session = scope?.sessions[tabID], session.selectedAgent == agent else { return }
        session.selectedModelRaw = preferredModelRaw
        codexCoordinator.normalizeCodexSelectionForSession(session, preservingExplicitEffort: true)
        scope?.persistence.scheduleSave(for: session)
    }

    func rawToolResultPayloadForRendering(tabID: UUID, itemID: UUID) -> String? {
        guard let payload = scope?.sessions[tabID]?.ephemeralToolResultPayloadByItemID[itemID],
              !payload.isEmpty
        else { return nil }
        return payload
    }

    func activeTranscriptAnalyticsSnapshot(
        tabID: UUID?,
        fallbackAgent: AgentProviderKind
    ) -> AgentTranscriptAnalyticsSnapshot {
        guard let tabID, let session = scope?.sessions[tabID] else {
            return .init(selectedAgent: fallbackAgent)
        }
        return session.transcriptAnalyticsSnapshot
    }

    // MARK: - Clear, Rename, Deletion & Restoration

    @discardableResult
    func clearChat(
        tabID: UUID,
        routeID: Int,
        approvalStore: ApplyEditsApprovalStore,
        claudeCoordinator: ClaudeAgentModeCoordinator,
        codexCoordinator: CodexAgentModeCoordinator
    ) -> AgentTabSession? {
        guard let scope, let session = scope.sessions[tabID] else { return nil }
        scope.interactions(routeID: routeID, approvalStore: approvalStore).closeOracleBackground(for: session)

        session.setItemsSilently([], reason: .clearedChat)
        session.clearDerivedTranscriptCaches()
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.attachmentsPendingProviderConsumptionCleanup.removeAll()
        session.nextSequenceIndex = 0
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.isDirty = true

        // Detach before clearing the provider session ID so async cleanup cannot
        // restore the old conversation or affect a replacement controller.
        claudeCoordinator.prepareForConversationResetSync(session)
        // The cap described the process just torn down; the next process's runtime init reports its own.
        session.claudeAutoCompactWindowTokens = nil
        session.providerSessionID = nil
        if let hold = session.oversight.claudeContextAutoWakeHold {
            session.clearClaudeContextAutoWakeHold(matching: hold)
        }
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.pendingNonCodexUserInputTokenQueue.removeAll()
        session.activeNonCodexTurnTokenAccumulator = nil
        session.contextUsageSnapshot = nil
        session.contextCompactedAt = nil
        session.activeReasoningItemID = nil
        session.reasoningItemIDsByGroupID.removeAll()
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.codexReasoningSegmentsByKey.removeAll()
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.deferredActiveAgentRunTimerRollback = nil

        // Clear Codex-native identifiers and usage
        codexCoordinator.clearCodexSessionState(session)
        scope.persistence.scheduleSave(for: session)
        return session
    }

    func isSessionBlockingProviderOperations(tabID: UUID) -> Bool {
        scope?.sessions[tabID]?.subscriptionAccountBinding.blocksProviderOperations == true
    }

    func renameLiveSession(
        _ sessionID: UUID,
        writer: AgentSessionRuntimeStore.Writer,
        to name: String,
        localPersistence: AgentSessionPersistenceRuntime? = nil
    ) {
        writer.scope.executableHost?.workspaceActivation?.renameSavedSession(sessionID, to: name)
        let owner = (writer.scope === scope ? localPersistence : nil) ?? writer.scope.persistence
        owner.rename(writer.session, to: name)
    }

    func finishLocalRenameEffects(
        tabID: UUID,
        name: String,
        source: String,
        codexCoordinator: CodexAgentModeCoordinator
    ) {
        guard let scope, let session = scope.sessions[tabID] else { return }
        scope.mcp.handleObservedMCPStateChange(for: session)
        codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
            for: session,
            name: name,
            explicitThreadID: session.codexConversationID,
            source: source
        )
    }

    func prepareSessionForDeletion(
        tabID: UUID,
        expectedSessionID: UUID?,
        routeID: Int,
        approvalStore: ApplyEditsApprovalStore
    ) async throws -> AgentTabSession? {
        guard let scope else { return nil }
        let liveSession = scope.sessions[tabID]
        if let liveSession {
            guard await scope.interactions(routeID: routeID, approvalStore: approvalStore).awaitOracleBackgroundDrain(for: liveSession) else {
                throw CancellationError()
            }
            guard scope.sessions[tabID] === liveSession,
                  liveSession.activeAgentSessionID == expectedSessionID
            else { throw CancellationError() }
            // The user may have typed while that drained.
            guard !liveSession.holdsUnsentInput else {
                throw AgentManageMCPToolService.CleanupAuthorityFailure(subreason: "unsent_input")
            }
        }
        if let expectedSessionID {
            liveSession?.saveDebounceTask?.cancel()
            liveSession?.saveDebounceTask = nil
            liveSession?.saveRequestGeneration &+= 1
            scope.saveQueue.discardFollowUp(sessionID: expectedSessionID)
        }
        return liveSession
    }

    func restoreDirtyStateAfterFailedDelete(session: AgentTabSession) {
        session.isDirty = true
        scope?.persistence.scheduleSave(for: session)
    }

    func cleanupProviderConversation(
        for session: AgentTabSession,
        action: ProviderConversationCleanupAction,
        registry: ProviderConversationCleanupRegistry
    ) async -> ProviderConversationCleanupOutcome? {
        guard !session.subscriptionAccountBinding.blocksProviderOperations else { return nil }
        guard let handle = ProviderConversationCleanupHandle.resolved(
            provider: session.selectedAgent.rawValue,
            explicit: session.providerCleanupHandle,
            providerSessionID: session.providerSessionID,
            codexConversationID: session.codexConversationID,
            codexRolloutPath: session.codexRolloutPath
        ) else { return nil }

        let outcome: ProviderConversationCleanupOutcome = if let controller = session.codexController {
            await controller.cleanupConversation(handle, action: action)
        } else if let controller = session.claudeController {
            await controller.cleanupConversation(handle, action: action)
        } else if let provider = session.provider {
            await provider.cleanupConversation(handle, action: action)
        } else {
            await registry.cleanup(handle, action: action)
        }
        #if DEBUG
            print("[AgentModeVM] provider conversation cleanup action=\(action.rawValue) provider=\(handle.provider) status=\(outcome.status) message=\(outcome.message ?? "")")
        #endif
        return outcome
    }

    typealias LocalCleanupCurrencyCheck = @AgentSessionActor () -> Bool

    @discardableResult
    func cleanUpDeletedSessionRuntime(
        _ session: AgentTabSession,
        action: ProviderConversationCleanupAction,
        registry: ProviderConversationCleanupRegistry,
        interactionRuntime: AgentSessionInteractionRuntime,
        codexCoordinator: CodexAgentModeCoordinator,
        claudeCoordinator: ClaudeAgentModeCoordinator,
        localOnlyWhileCurrent: LocalCleanupCurrencyCheck? = nil,
        cancelPersistedLoad: @AgentSessionActor (AgentTabSession) -> Void,
        teardownApplyEditsSync: @AgentSessionActor (AgentTabSession) async -> Void,
        teardownMCPControl: @AgentSessionActor (AgentTabSession, Bool) async -> Void
    ) async -> ProviderConversationCleanupOutcome? {
        guard localOnlyWhileCurrent?() != false else { return nil }
        cancelPersistedLoad(session)
        session.cancelEphemeralRuntimeState()
        interactionRuntime.cancelPendingQuestion(for: session)
        interactionRuntime.cancelPendingApproval(for: session)
        interactionRuntime.cancelPendingApplyEditsReview(for: session, reason: "Session deleted")
        await teardownApplyEditsSync(session)
        guard localOnlyWhileCurrent?() != false else { return nil }
        AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
        if localOnlyWhileCurrent != nil {
            await teardownMCPControl(session, false)
            return nil
        }
        await session.teardownACPControllerIfPresent()
        await teardownMCPControl(session, true)
        let outcome = await cleanupProviderConversation(for: session, action: action, registry: registry)
        await session.disposeProviderIfPresent()
        await codexCoordinator.shutdownCodexSession(session)
        await claudeCoordinator.shutdownClaudeSession(session)
        return outcome
    }

    func beginSessionRestorationRetry(
        tabID: UUID,
        expectedSession: AgentTabSession? = nil,
        cancelPersistedLoad: @AgentSessionActor (AgentTabSession) -> Void
    ) -> (session: AgentTabSession, token: AgentSessionRestorationBindingToken?)? {
        guard let session = scope?.sessions[tabID],
              expectedSession == nil || expectedSession === session,
              session.qualifiedRestorationReadiness.terminalFailure != nil || session.qualifiedRestorationReadiness.isInterrupted,
              !session.runState.isActive
        else { return nil }
        cancelPersistedLoad(session)
        let generation = session.beginPersistentBindingTransition()
        session.finishPersistentBindingTransition(generation: generation)
        let token = session.currentRestorationBindingToken
        session.hasLoadedPersistedState = false
        return (session, token)
    }

    func isSessionRestorationAuthoritative(
        tabID: UUID,
        session: AgentTabSession,
        expectedToken: AgentSessionRestorationBindingToken?
    ) -> Bool {
        guard scope?.sessions[tabID] === session,
              session.currentRestorationBindingToken == expectedToken
        else { return false }
        return session.qualifiedRestorationReadiness.isAuthoritative
    }

    func lastActivityDate(forTabID tabID: UUID) -> Date? {
        scope?.sessions[tabID]?.lastActivityAt
    }

    func lastUserMessageDate(forTabID tabID: UUID) -> Date? {
        guard let session = scope?.sessions[tabID] else { return nil }
        if let cached = session.lastUserMessageAt {
            return cached
        }
        return AgentTranscriptIO.lastUserInteractionDate(in: session.items)
    }

    func isUnsentForegroundDraft(forTabID tabID: UUID) -> Bool? {
        scope?.sessions[tabID].map { $0.localConversationOrigin == .foregroundDraft }
    }

    func isSessionUntouchedForNewSessionSwallow(tabID: UUID, hasLinkedSession: Bool) -> Bool {
        guard let session = scope?.sessions[tabID],
              session.isUnsentForegroundComposer || hasLinkedSession
        else {
            return false
        }

        // If this tab points at a persisted session that has not finished loading,
        // treat it as unknown instead of empty to avoid false positives.
        if session.operationAdmissionFailureMessage != nil {
            return false
        }
        if session.activeAgentSessionID != nil && !session.hasLoadedPersistedState {
            return false
        }

        let hasTranscript = !session.transcript.turns.isEmpty || !session.items.isEmpty
        let hasDraft = !session.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPendingAttachments = !session.pendingFileAttachments.isEmpty || !session.pendingTaggedFileAttachments.isEmpty
        let hasPendingInteraction = session.runState == .waitingForUser
            || session.hasPendingQuestionUI
            || session.pendingApproval != nil
            || session.hasPendingCodexHookReviewWait
            || session.pendingPermissionsRequest != nil
            || session.pendingApplyEditsReview != nil
        let hasActiveRun = session.runState.isActive

        return !(hasTranscript || hasDraft || hasPendingAttachments || hasPendingInteraction || hasActiveRun)
    }

    func requireSessionConfigurationAdmission(
        _ session: AgentTabSession,
        creationHandle: AgentSessionCreationHandle?,
        requireCurrentCreation: @AgentSessionActor (AgentSessionCreationHandle) throws -> Void,
        admitCommand: @AgentSessionActor (UUID, AgentSessionRuntimeStore.CommandRequirement) throws -> AgentSessionRuntimeStore.Command?
    ) throws {
        try Task.checkCancellation()
        guard !session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(AgentTabSession.loadingAdmissionFailureMessage)
        }
        if let creationHandle {
            guard creationHandle.session === session else { throw AgentModeViewModel.PersistentBindingMutationError.staleTransition }
            try requireCurrentCreation(creationHandle)
            guard case .preparing = session.creationState?.phase else {
                throw MCPError.invalidParams("Initial session configuration is already prepared. Retry its save or create a new session.")
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let sessionID = session.activeAgentSessionID,
              let command = try admitCommand(sessionID, creationHandle.map { .creation($0) } ?? .restored),
              command.writer.session === session
        else { throw AgentModeViewModel.PersistentBindingMutationError.staleTransition }
    }

    func failSessionCreation(
        _ handle: AgentSessionCreationHandle?,
        message: String,
        isCurrentCreation: @AgentSessionActor (AgentSessionCreationHandle) -> Bool
    ) {
        guard let handle, isCurrentCreation(handle) else { return }
        handle.session.failCreationPreparation(handle, message: message)
    }

    func captureSessionCreationRetry(
        for session: AgentTabSession,
        isCurrentCreation: @AgentSessionActor (AgentSessionCreationHandle) -> Bool
    ) -> AgentSessionCreationHandle? {
        guard scope?.sessions[session.tabID] === session,
              let handle = session.captureCreationRetryHandle(),
              isCurrentCreation(handle)
        else { return nil }
        return handle
    }

    // MARK: - Reconnect

    struct ReconnectCandidate: Equatable {
        let target: AgentModeRunService.ReconnectTarget
        let isEnabled: Bool
    }

    func resolveReconnectCandidate(
        command: AgentSessionRuntimeStore.Command,
        tabID: UUID,
        workspaceID: UUID
    ) -> ReconnectCandidate? {
        guard command.writer.scope === scope,
              command.identity.workspaceID == workspaceID,
              command.writer.session.tabID == tabID,
              let target = AgentModeRunService.ReconnectTarget(command),
              let execution = command.writer.scope.execution
        else { return nil }
        return ReconnectCandidate(
            target: target,
            isEnabled: execution.canReconnect(target, command: command)
        )
    }

    func executeReconnect(
        _ target: AgentModeRunService.ReconnectTarget,
        command: AgentSessionRuntimeStore.Command,
        claimMutation: @AgentSessionActor (AgentTabSession) -> AgentSessionComposerSubmitClaim?,
        releaseClaim: @AgentSessionActor (AgentSessionComposerSubmitClaim) -> Void,
        isStillCurrent: @escaping @AgentSessionActor () -> Bool
    ) async -> Bool {
        guard command.writer.scope === scope,
              let execution = command.writer.scope.execution,
              execution.canReconnect(target, command: command),
              let claim = claimMutation(command.writer.session)
        else { return false }
        defer { releaseClaim(claim) }
        return await execution.reconnect(target, claim: claim) {
            isStillCurrent()
        }
    }

    // MARK: - Slash Skill Session Snapshot

    struct SlashSkillSessionSnapshot: Equatable {
        let sessionObjectID: ObjectIdentifier
        let selectedAgent: AgentProviderKind
        let persistentBinding: AgentPersistentSessionBindingIdentity?
        let bindingTransitionGeneration: UInt64
        let claudeControllerID: ObjectIdentifier?
    }

    func captureSlashSkillSessionSnapshot(forTabID tabID: UUID) -> SlashSkillSessionSnapshot? {
        guard let session = scope?.sessions[tabID] else { return nil }
        return SlashSkillSessionSnapshot(
            sessionObjectID: ObjectIdentifier(session),
            selectedAgent: session.selectedAgent,
            persistentBinding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            claudeControllerID: session.claudeController.map(ObjectIdentifier.init)
        )
    }

    func matchesSlashSkillSessionSnapshot(
        _ snapshot: SlashSkillSessionSnapshot,
        tabID: UUID
    ) -> Bool {
        guard let session = scope?.sessions[tabID] else { return false }
        return ObjectIdentifier(session) == snapshot.sessionObjectID
            && session.selectedAgent == snapshot.selectedAgent
            && session.persistentSessionBindingIdentity == snapshot.persistentBinding
            && session.bindingTransitionGeneration == snapshot.bindingTransitionGeneration
            && session.claudeController.map(ObjectIdentifier.init) == snapshot.claudeControllerID
    }

    func claudeSlashRuntimeInfo(
        forTabID tabID: UUID,
        isCurrent: @AgentSessionActor () -> Bool
    ) async -> (commands: [NativeAgentRuntimeSlashCommand], canCompact: Bool)? {
        guard let scope, let session = scope.sessions[tabID] else { return nil }
        let commands = await session.claudeController?.availableSlashCommands() ?? []
        guard isCurrent() else { return nil }
        let canCompact: Bool = if let links = scope.linkExecution {
            await links.agentSessionLinkCompactSupport(for: session) == .claudeCode
        } else {
            false
        }
        return (commands, canCompact)
    }
}
