import Combine
import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS

/// Wave 2.5 host boundary for `AgentModeViewModel` MCPControlPlane, RunLifecycle,
/// ModelSelection, MCPTargetAdmission, ProviderSwitch, SessionHandoff, ProviderBindings,
/// Reconnect, and MCPModelParameters.
///
/// Annotated `@MainActor` today so W4 flips this file alongside `AgentSessionRuntimeHost`
/// to `@AgentSessionActor`. Async entry points take `Sendable` identifiers/values and
/// return `Sendable` snapshots rather than leaking `AgentTabSession` references across
/// the ViewModel boundary.
extension AgentSessionRuntimeHost {
    // MARK: - Reconnect

    func w25_resolveReconnectCandidate(
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID
    ) -> AgentSessionAdministrationRuntime.ReconnectCandidate? {
        guard let command = w25_admittedCommand(sessionID: sessionID, expectedWorkspaceID: workspaceID) else {
            return nil
        }
        return scope.administration.resolveReconnectCandidate(
            command: command,
            tabID: tabID,
            workspaceID: workspaceID
        )
    }

    func w25_executeReconnect(
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        isPresentationCurrent: @escaping @MainActor @Sendable () async -> Bool
    ) async -> Bool {
        guard let candidate = w25_resolveReconnectCandidate(
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: workspaceID
        ), candidate.isEnabled else { return false }
        return await w25_executeReconnect(
            candidate.target,
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: workspaceID,
            isPresentationCurrent: isPresentationCurrent
        )
    }

    func w25_executeReconnect(
        _ target: AgentModeRunService.ReconnectTarget,
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        isPresentationCurrent: @escaping @MainActor @Sendable () async -> Bool
    ) async -> Bool {
        guard await isPresentationCurrent(),
              let command = w25_admittedCommand(sessionID: sessionID, expectedWorkspaceID: workspaceID),
              command.writer.session.tabID == tabID
        else { return false }
        let expectedScope = scope
        let expectedSession = command.writer.session
        return await scope.administration.executeReconnect(
            target,
            command: command,
            claimMutation: { [weak self] _ in
                self?.w25_claimExistingSessionMutation(
                    command: command,
                    allowsPendingStartWithdrawal: false
                )
            },
            releaseClaim: { [weak self] claim in
                _ = self?.scope.submissions.release(claim)
            },
            isStillCurrent: { [weak self, weak expectedScope, weak expectedSession] in
                guard let self, let expectedScope, let expectedSession else { return false }
                return scope === expectedScope
                    && !scope.isRetiring
                    && scope.sessions[tabID] === expectedSession
                    && expectedSession.activeAgentSessionID == sessionID
                    && command.isCurrent
                    && command.identity.workspaceID == workspaceID
            }
        )
    }

    // MARK: - Provider Bindings

    enum W25ClaudeEffortResult: Equatable {
        case applied(tabID: UUID)
        case unsupported
        case notClaudeSession
    }

    func w25_setAutoEditEnabled(
        _ enabled: Bool,
        owner: AgentModeViewModel.ModelSelectionOwner,
        approvalStore: ApplyEditsApprovalStore
    ) -> Bool {
        guard let session = w25SettingTargetSync(owner) else { return false }
        return scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .setAutoEditEnabled(enabled, for: session) != nil
    }

    func w25_setClaudeEffortLevel(
        _ level: ClaudeCodeEffortLevel, owner: AgentModeViewModel.ModelSelectionOwner?
    ) -> W25ClaudeEffortResult {
        guard let owner else {
            providerBindingService.setClaudeEffortLevel(level)
            return .notClaudeSession
        }
        guard let tabID = w25SettingTargetSync(owner)?.tabID else { return .unsupported }
        switch scope.administration.setClaudeEffortLevel(
            level,
            tabID: tabID,
            providerBindingService: providerBindingService,
            claudeCoordinator: claudeCoordinator
        ) {
        case .applied:
            return .applied(tabID: tabID)
        case .unsupported:
            return .unsupported
        case .notClaudeSession:
            providerBindingService.setClaudeEffortLevel(level)
            return .notClaudeSession
        }
    }

    func w25_restoreClaudeEffort(from persisted: AgentSession, tabID: UUID) {
        guard let session = scope.sessions[tabID] else { return }
        scope.administration.restoreClaudeEffort(
            from: persisted,
            to: session,
            claudeCoordinator: claudeCoordinator
        )
    }

    /// Returns the tab ID whose active bindings should refresh if the current tab was affected.
    func w25_providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool,
        currentTabID: UUID?
    ) -> UUID? {
        if bumpProviderBindingRevision {
            providerBindingService.bumpRevision(for: providerID)
        }
        if providerBindingService.preferences.securePermissions == nil {
            applyProviderPermissionPreferenceChange(providerID)
        }
        var updatedActiveTabID: UUID?
        providerBindingService.providerPreferenceChanged(
            providerID: providerID,
            sessions: Array(scope.sessions.values),
            currentTabID: currentTabID,
            codexCoordinator: codexCoordinator,
            scheduleSave: { [weak scope] tabID in
                scope?.persistence.scheduleSave(for: tabID)
            },
            updateActiveBindings: { session in
                updatedActiveTabID = session.tabID
            }
        )
        return updatedActiveTabID
    }

    // MARK: - MCP Model Parameters

    struct W25ModelParameterSelectionRollback: Equatable {
        struct Change: Equatable {
            let previousSelection: ACPModelParameterSelection?
            let stagedSelection: ACPModelParameterSelection
            let selectionRevision: UInt64
        }

        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let sessionID: UUID?
        let persistentBinding: AgentPersistentSessionBindingIdentity?
        let changes: [Change]
    }

    func w25_stageModelParameters(
        tabID: UUID,
        agent: AgentProviderKind,
        modelRaw: String,
        selections: [ACPModelParameterSelection]
    ) throws -> (rollback: AgentSessionComposerSubmitRuntime.ModelParameterRollback, didStore: Bool) {
        guard let session = scope.sessions[tabID] else {
            throw MCPError.internalError("Failed to resolve the Agent session for model parameter configuration.")
        }
        var didStore = false
        let rollback = try AgentSessionComposerSubmitRuntime.stageModelParameters(selections, for: session) {
            didStore = try AgentSessionComposerSubmitRuntime.storeModelParameters(
                selections,
                for: session,
                agent: agent,
                model: modelRaw
            )
        }
        return (rollback, didStore)
    }

    func w25_rollbackModelParameters(
        _ rollback: AgentSessionComposerSubmitRuntime.ModelParameterRollback
    ) -> UUID? {
        let tabID = rollback.session.tabID
        guard let session = scope.sessions[tabID],
              AgentSessionComposerSubmitRuntime.rollbackModelParameters(rollback, for: session)
        else { return nil }
        scope.persistence.scheduleSave(for: session)
        return tabID
    }

    func w25_applyModelParameters(
        tabID: UUID,
        selections: [ACPModelParameterSelection]
    ) throws -> Bool {
        guard let session = scope.sessions[tabID] else {
            throw MCPError.internalError("Failed to resolve the Agent session for model parameter configuration.")
        }
        let didStore = try AgentSessionComposerSubmitRuntime.storeModelParameters(
            selections,
            for: session,
            agent: session.selectedAgent,
            model: session.selectedModelRaw
        )
        if didStore {
            scope.persistence.scheduleSave(for: tabID)
        }
        return didStore
    }

    // MARK: - Session Handoff

    struct W25HandoffPayloadSource {
        let agent: AgentProviderKind
        let modelRaw: String
        let transcript: AgentTranscript
    }

    func w25_handoffPayloadSource(
        tabID: UUID,
        upToItemID: UUID?
    ) async -> W25HandoffPayloadSource? {
        guard let session = scope.sessions[tabID],
              let transcript = scope.handoff.resolvedHandoffSourceTranscript(
                  for: session,
                  upToItemID: upToItemID
              )
        else { return nil }
        return W25HandoffPayloadSource(
            agent: session.selectedAgent,
            modelRaw: session.selectedModelRaw,
            transcript: transcript
        )
    }

    func w25_resolvedHandoffSourceTranscript(
        tabID: UUID,
        upToItemID: UUID?
    ) async -> AgentTranscript? {
        guard let session = scope.sessions[tabID] else { return nil }
        return scope.handoff.resolvedHandoffSourceTranscript(for: session, upToItemID: upToItemID)
    }

    struct W25HandoffSourceSnapshot {
        let sessionObjectID: ObjectIdentifier
        let activeAgentSessionID: UUID?
        let bindingToken: AgentSessionRestorationBindingToken?
        let agent: AgentProviderKind
        let modelRaw: String
        let parameters: [ACPModelParameterSelection]
        let autoEditEnabled: Bool
        let parentLinkEndpoint: DomainAgentSessionLinkEndpointIdentity?
        let transcript: AgentTranscript
        let worktreeSnapshot: AgentModeHandoffSourceWorktreeSnapshot
    }

    func w25_captureHandoffSourceSnapshot(
        sourceTabID: UUID,
        upToItemID: UUID,
        worktreeBindingState: @escaping @MainActor @Sendable (UUID, UUID) async -> AgentSessionWorktreeBindingState
    ) async throws -> W25HandoffSourceSnapshot {
        guard let sourceSession = scope.sessions[sourceTabID] else {
            throw AgentSessionError.noActiveWorkspace
        }
        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        let sessionObjectID = ObjectIdentifier(sourceSession)
        let activeAgentSessionID = sourceSession.activeAgentSessionID
        let bindingToken = sourceSession.currentRestorationBindingToken
        let agent = sourceSession.selectedAgent
        let modelRaw = sourceSession.selectedModelRaw
        let parameters = sourceSession.acpModelParameterSelections
        let autoEditEnabled = sourceSession.autoEditEnabled
        let parentLinkEndpoint = scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: sourceTabID)
        guard let transcript = scope.handoff.resolvedHandoffSourceTranscript(
            for: sourceSession,
            upToItemID: upToItemID
        ) else {
            throw AgentSessionError.invalidHandoffCutoff
        }
        let precomputedWorktreeState: AgentSessionWorktreeBindingState? = if let activeAgentSessionID {
            await worktreeBindingState(activeAgentSessionID, sourceTabID)
        } else {
            nil
        }
        guard scope.sessions[sourceTabID] === sourceSession,
              sourceSession.currentRestorationBindingToken == bindingToken,
              sourceSession.operationAdmissionFailureMessage == nil
        else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        let worktreeSnapshot = try scope.handoff.captureHandoffSourceWorktreeSnapshot(
            sourceTabID: sourceTabID,
            sourceSession: sourceSession,
            worktreeBindingState: { _, _ in precomputedWorktreeState ?? .unavailable }
        )
        return W25HandoffSourceSnapshot(
            sessionObjectID: sessionObjectID,
            activeAgentSessionID: activeAgentSessionID,
            bindingToken: bindingToken,
            agent: agent,
            modelRaw: modelRaw,
            parameters: parameters,
            autoEditEnabled: autoEditEnabled,
            parentLinkEndpoint: parentLinkEndpoint,
            transcript: transcript,
            worktreeSnapshot: worktreeSnapshot
        )
    }

    func w25_validateHandoffSourceAndMakeCreationClaim(
        sourceTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedBindingToken: AgentSessionRestorationBindingToken?,
        workspaceID: UUID
    ) async throws -> AgentSessionCreationClaim {
        guard let sourceSession = scope.sessions[sourceTabID],
              ObjectIdentifier(sourceSession) == expectedSessionObjectID,
              sourceSession.currentRestorationBindingToken == expectedBindingToken,
              sourceSession.operationAdmissionFailureMessage == nil
        else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        return AgentSessionCreationClaim(workspaceID: workspaceID)
    }

    func w25_configureHandoffDestination(
        destTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?,
        sourceAgent: AgentProviderKind,
        sourceModel: String,
        sourceParameters: [ACPModelParameterSelection],
        sourceAutoEditEnabled: Bool,
        migratedItems: [AgentChatItem],
        payload: String,
        upToItemID: UUID
    ) async -> Bool {
        guard let destSession = scope.sessions[destTabID],
              ObjectIdentifier(destSession) == expectedSessionObjectID
        else { return false }
        scope.handoff.configureHandoffDestinationSession(
            destSession,
            destinationAgent: destinationAgent,
            destinationModelRaw: destinationModelRaw,
            destinationReasoningEffortRaw: destinationReasoningEffortRaw,
            sourceAgent: sourceAgent,
            sourceModel: sourceModel,
            sourceParameters: sourceParameters,
            sourceAutoEditEnabled: sourceAutoEditEnabled,
            migratedItems: migratedItems,
            payload: payload,
            upToItemID: upToItemID
        )
        return true
    }

    func w25_stageHandoffDurableExecutionGateIfNeeded(
        destTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        hasWorktreeBindings: Bool,
        hasAuthorizationCheck: Bool
    ) async -> Bool {
        let needsDurableGate = hasWorktreeBindings && (workspaceActivation != nil || hasAuthorizationCheck)
        guard needsDurableGate,
              let destSession = scope.sessions[destTabID],
              ObjectIdentifier(destSession) == expectedSessionObjectID
        else { return needsDurableGate }
        scope.handoff.stageHandoffDestinationDurableExecutionGate(on: destSession)
        return true
    }

    func w25_handoffDestinationBindingTokenMatches(
        destTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedToken: AgentSessionRestorationBindingToken
    ) async -> Bool {
        guard let destSession = scope.sessions[destTabID],
              ObjectIdentifier(destSession) == expectedSessionObjectID
        else { return false }
        return destSession.currentRestorationBindingToken == expectedToken
    }

    func w25_clearHandoffDurableExecutionGate(
        destTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier
    ) async {
        guard let destSession = scope.sessions[destTabID],
              ObjectIdentifier(destSession) == expectedSessionObjectID
        else { return }
        scope.handoff.clearHandoffDestinationDurableExecutionGate(on: destSession)
    }

    func w25_installHandoffDestinationWorktreeBindings(
        _ snapshot: AgentModeHandoffSourceWorktreeSnapshot,
        sourceTabID: UUID,
        sourceSessionObjectID: ObjectIdentifier,
        destinationTabID: UUID,
        destinationSessionObjectID: ObjectIdentifier,
        worktreeBindingState: @escaping @MainActor @Sendable (UUID, UUID) async -> AgentSessionWorktreeBindingState,
        transitionBindings: @escaping @MainActor @Sendable ([AgentSessionWorktreeBinding], UUID) async throws -> Void,
        beforeInstall: (@MainActor @Sendable () async -> Void)? = nil
    ) async throws {
        guard let sourceSession = scope.sessions[sourceTabID],
              ObjectIdentifier(sourceSession) == sourceSessionObjectID,
              let destSession = scope.sessions[destinationTabID],
              ObjectIdentifier(destSession) == destinationSessionObjectID
        else {
            throw AgentSessionWorktreeRuntime.TransitionError.stale
        }
        try await scope.handoff.withHandoffWorktreeInstallGate(on: destSession) {
            await beforeInstall?()
            try Task.checkCancellation()
            try await self.scope.handoff.installHandoffDestinationWorktreeBindings(
                snapshot,
                sourceTabID: sourceTabID,
                sourceSession: sourceSession,
                destinationTabID: destinationTabID,
                destinationSession: destSession,
                worktreeBindingState: { sessionID, tabID in
                    await worktreeBindingState(sessionID, tabID)
                },
                transitionBindings: { installBindings, destinationSessionID in
                    try await transitionBindings(installBindings, destinationSessionID)
                },
                beforeInstall: nil
            )
        }
    }

    func w25_handoffConfiguredDestinationWriterIdentity(
        sessionID: UUID,
        destTabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedBindingToken: AgentSessionRestorationBindingToken
    ) async -> AgentSessionRuntimeStore.WriterIdentity? {
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
              writer.scope === scope,
              writer.session.tabID == destTabID,
              ObjectIdentifier(writer.session) == expectedSessionObjectID,
              writer.restoration == expectedBindingToken
        else { return nil }
        return writer.identity
    }

    func w25_sourceBindingTokenMatches(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedBindingToken: AgentSessionRestorationBindingToken?
    ) -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        return session.currentRestorationBindingToken == expectedBindingToken
    }

    func w25_observerEndpoint(tabID: UUID) async -> DomainAgentSessionLinkEndpointIdentity? {
        scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID)
    }

    // MARK: - Model Selection & Run Presentation

    struct W25CodexSelectionSnapshot: Equatable {
        let modelRaw: String
        let reasoningEffortRaw: String?
    }

    struct W25RunPresentationSeed: Equatable {
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let isActive: Bool
        let isMCPControlled: Bool
        let activeAgentRunStartedAt: Date?
    }

    struct W25RunPresentationCallbacks {
        let activityChanged: @MainActor @Sendable (UUID, ObjectIdentifier, Bool, Date?) -> Void
        let refresh: @MainActor @Sendable (UUID, ObjectIdentifier, Bool, AgentSessionPresentationRefreshScope) -> Void
        let turnComplete: @MainActor @Sendable (UUID, ObjectIdentifier, AgentAttentionSessionSnapshot, String?) -> Void
        let turnFailed: @MainActor @Sendable (UUID, ObjectIdentifier, AgentAttentionSessionSnapshot, String?) -> Void
        let assistantDelta: @MainActor @Sendable (UUID, ObjectIdentifier, AgentModeViewModel.AssistantPresentationRequest, Bool) -> Void
        let derivedTranscript: @MainActor @Sendable (UUID, ObjectIdentifier, Bool) -> Void
        let prepareTerminal: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let composerClaim: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let composerStartWithdrawal: @MainActor @Sendable (UUID, ObjectIdentifier, UUID) -> Void
        let steerReady: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let binding: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let interaction: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let elapsedTime: @MainActor @Sendable (UUID, ObjectIdentifier, Date?) -> Void
        let runState: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let oversightBinding: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let oversightProjection: @MainActor @Sendable (UUID, ObjectIdentifier, [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps]) -> Void
        let oversightPolicy: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let worktreeOperations: @MainActor @Sendable (UUID, ObjectIdentifier) -> Void
        let draftChanged: @MainActor @Sendable (UUID, ObjectIdentifier, String) -> Void
        let draftRestored: @MainActor @Sendable (UUID, ObjectIdentifier, AgentComposerDraftRestorationEvent) -> Void
        let modelConfiguration: @MainActor @Sendable (UUID, ObjectIdentifier, AgentModelCatalogSelection) -> Void
        let reasoningEffort: @MainActor @Sendable (UUID, ObjectIdentifier, String?) -> Void
        let mcpControl: @MainActor @Sendable (UUID, ObjectIdentifier, Bool) -> Void
        let hydration: @MainActor @Sendable (UUID, ObjectIdentifier, AgentSessionHydrationProjection, String, String?) -> Void
        let saveCommitted: @MainActor @Sendable (UUID, ObjectIdentifier, AgentSessionSaveRuntime.Receipt, Int) -> Void
        let codexSelection: @MainActor @Sendable (UUID, ObjectIdentifier, String, String?) -> Void
        let seed: @MainActor @Sendable (W25RunPresentationSeed) -> Void
        let isWindowPresentationCurrent: @Sendable (UUID?) -> Bool
        let isPresenterHostCurrent: @Sendable () -> Bool
        let hasPreparedForWindowClose: @Sendable () -> Bool
        let hasDetachedClosingPresentation: @Sendable () -> Bool
        let isActivelyPresenting: @Sendable (UUID) -> Bool
        let canPublishActiveTranscriptBindings: @Sendable (UUID, ObjectIdentifier) -> Bool
        let sessionDisplayName: @Sendable (UUID) -> String?
    }

    func w25_rawToolResultPayloadForRendering(tabID: UUID, itemID: UUID) -> String? {
        scope.administration.rawToolResultPayloadForRendering(tabID: tabID, itemID: itemID)
    }

    func w25_activeTranscriptAnalyticsSnapshot(
        tabID: UUID?,
        fallbackAgent: AgentProviderKind
    ) -> AgentTranscriptAnalyticsSnapshot {
        scope.administration.activeTranscriptAnalyticsSnapshot(
            tabID: tabID,
            fallbackAgent: fallbackAgent
        )
    }

    func w25_canMutateCursorComposerModel(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier
    ) -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID,
              !session.runState.isActive
        else { return false }
        return true
    }

    func w25_selectACPModelParameter(
        _ target: ACPModelParameterSelection,
        owner: AgentModeViewModel.ModelSelectionOwner,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        isMCPControlled: Bool,
        workspacePath: String?,
        openCodeParameters: OpenCodeACPModelParameterSnapshot?
    ) -> Bool {
        guard w25SettingTargetSync(owner) != nil else { return false }
        return scope.administration.selectACPModelParameter(
            target,
            tabID: owner.tabID,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            isMCPControlled: isMCPControlled,
            workspacePath: workspacePath,
            openCodeParameters: openCodeParameters
        )
    }

    func w25_clearCursorModelParameter(
        _ identity: ACPModelParameterIdentity,
        owner: AgentModeViewModel.ModelSelectionOwner,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        isMCPControlled: Bool
    ) -> AgentSessionAdministrationRuntime.ClearCursorModelParameterResult? {
        guard w25SettingTargetSync(owner) != nil else { return nil }
        return scope.administration.clearCursorModelParameter(
            identity,
            tabID: owner.tabID,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            isMCPControlled: isMCPControlled
        )
    }

    /// The model or Cursor setting that came with a picker choice of the current provider.
    func w25ApplyPickedSettings(_ pick: AgentProviderPick, to session: AgentTabSession) {
        let owner = AgentModeViewModel.ModelSelectionOwner(
            host: ObjectIdentifier(self), session: ObjectIdentifier(session), tabID: session.tabID,
            binding: session.persistentSessionBindingIdentity, generation: session.bindingTransitionGeneration
        )
        let current = session.selectedModelRaw
        // A setting is chosen for a base model, which can already be selected with other settings.
        let keepsModel = pick.modelRaw == current || pick.cursorParameter != nil
            && ACPModelParameterIdentity.canonicalBaseModelRaw(pick.modelRaw, providerID: .cursor)
            == ACPModelParameterIdentity.canonicalBaseModelRaw(current, providerID: .cursor)
        if !keepsModel { _ = w25_applyModelSelection(owner: owner, agent: pick.agent, model: pick.modelRaw, changingProvider: false) }
        let model = session.selectedModelRaw
        switch pick.cursorParameter {
        case let .select(parameter):
            _ = w25_selectACPModelParameter(
                parameter, owner: owner, selectedAgent: pick.agent, selectedModelRaw: model,
                isMCPControlled: false, workspacePath: nil, openCodeParameters: nil
            )
        case let .clear(identity):
            _ = w25_clearCursorModelParameter(identity, owner: owner, selectedAgent: pick.agent, selectedModelRaw: model, isMCPControlled: false)
        case nil: break
        }
    }

    func w25_applyRunActivity(tabID: UUID, isActive: Bool) -> Date? {
        guard let session = scope.sessions[tabID] else { return nil }
        AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive)
        return session.activeAgentRunStartedAt
    }

    func w25_applyRunActivityForExactSession(
        _ session: AgentTabSession,
        isActive: Bool
    ) -> (tabID: UUID, isCurrentSlot: Bool, startedAt: Date?) {
        AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: isActive)
        let tabID = session.tabID
        let isCurrent = scope.sessions[tabID] === session
        return (tabID, isCurrent, session.activeAgentRunStartedAt)
    }

    func w25_activeAgentRunStartedAt(tabID: UUID) -> Date? {
        scope.sessions[tabID]?.activeAgentRunStartedAt
    }

    func w25_synchronizeRunPresentationAttachments(
        previousSessionObjectIDs: [UUID: ObjectIdentifier],
        canAttach: Bool,
        callbacks: W25RunPresentationCallbacks
    ) -> [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment] {
        var changedTabIDs: Set<UUID> = []
        for (tabID, oldIdentity) in previousSessionObjectIDs {
            if scope.sessions[tabID].map(ObjectIdentifier.init) != oldIdentity {
                changedTabIDs.insert(tabID)
                if let attachment = w25Aux.runPresentationAttachments.removeValue(forKey: oldIdentity) {
                    scope.presentation.detach(attachment)
                }
            }
        }
        guard canAttach else {
            w25_refreshSnapshotCaches(for: changedTabIDs)
            return w25Aux.runPresentationAttachments
        }
        scope.installDetachedNotificationSink(routeID: routeID)
        let candidates = scope.sessions.values.filter { session in
            let identity = ObjectIdentifier(session)
            return previousSessionObjectIDs[session.tabID] != identity
                || w25Aux.runPresentationAttachments[identity] == nil
        }
        for session in candidates {
            changedTabIDs.insert(session.tabID)
        }
        w25_attachRunPresentations(candidates, attachments: &w25Aux.runPresentationAttachments, callbacks: callbacks)
        w25_refreshSnapshotCaches(for: changedTabIDs)
        return w25Aux.runPresentationAttachments
    }

    func w25_attachSelectedHostWriterIfNeeded(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        workspaceID: UUID,
        carrierSessionID: UUID?,
        callbacks: W25RunPresentationCallbacks
    ) -> [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment] {
        guard w25Aux.runPresentationAttachments[expectedSessionObjectID] == nil,
              let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID,
              !scope.isRetiring,
              let activation = workspaceActivation,
              activation.retainedCarrierSessionID == nil,
              activation.key.owner.workspaceID == workspaceID,
              session.parentSessionID == nil,
              let sessionID = session.activeAgentSessionID,
              carrierSessionID == sessionID,
              session.persistentSessionBindingIdentity?.workspaceID == workspaceID,
              session.qualifiedRestorationReadiness.isAuthoritative,
              (try? scope.admit(session: session, expectedWorkspaceID: workspaceID)) != nil
        else { return w25Aux.runPresentationAttachments }
        w25_attachRunPresentations([session], attachments: &w25Aux.runPresentationAttachments, callbacks: callbacks)
        w25_refreshSnapshotCache(for: session)
        return w25Aux.runPresentationAttachments
    }

    private func w25_attachRunPresentations(
        _ candidates: some Sequence<AgentTabSession>,
        attachments: inout [ObjectIdentifier: AgentSessionPresentationRuntime.Attachment],
        callbacks: W25RunPresentationCallbacks
    ) {
        let dispatcher = w25PresentationDispatcher
        for session in candidates {
            let tabID = session.tabID
            let identity = ObjectIdentifier(session)
            let sink = AgentSessionPresentationRuntime.Sink(
                activityChanged: { [weak self] session, isActive in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let startedAt = session.activeAgentRunStartedAt
                    dispatcher.enqueue { callbacks.activityChanged(tabID, objectID, isActive, startedAt) }
                },
                refresh: { [weak self] session, urgent, scope in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.refresh(tabID, objectID, urgent, scope) }
                },
                turnComplete: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let snapshot = Self.w25AttentionSessionSnapshot(for: session, includeInteraction: false)
                    let preview = self?.w25_latestAssistantPreviewText(for: session)
                    dispatcher.enqueue { callbacks.turnComplete(tabID, objectID, snapshot, preview) }
                },
                turnFailed: { [weak self] session, error in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let snapshot = Self.w25AttentionSessionSnapshot(for: session, includeInteraction: false)
                    dispatcher.enqueue { callbacks.turnFailed(tabID, objectID, snapshot, error) }
                },
                assistantDelta: { [weak self] session, revision, generation in
                    guard let self else { return }
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let (request, canAdmitRuntime) = w25MakeAssistantPresentationRequestSync(
                        session: session,
                        sourceItemsRevision: revision,
                        flushGeneration: generation
                    )
                    dispatcher.enqueue { callbacks.assistantDelta(tabID, objectID, request, canAdmitRuntime) }
                },
                derivedTranscript: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let isRunning = session.runState == .running
                    dispatcher.enqueue { callbacks.derivedTranscript(tabID, objectID, isRunning) }
                },
                prepareTerminal: { session in
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.prepareTerminal(tabID, objectID) }
                },
                composerClaim: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.composerClaim(tabID, objectID) }
                },
                composerStartWithdrawal: { [weak self] session, attemptID in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.composerStartWithdrawal(tabID, objectID, attemptID) }
                },
                steerReady: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.steerReady(tabID, objectID) }
                },
                binding: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.binding(tabID, objectID) }
                },
                interaction: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.interaction(tabID, objectID) }
                },
                elapsedTime: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let startedAt = session.activeAgentRunStartedAt
                    dispatcher.enqueue { callbacks.elapsedTime(tabID, objectID, startedAt) }
                },
                runState: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.runState(tabID, objectID) }
                },
                oversightBinding: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.oversightBinding(tabID, objectID) }
                },
                oversightProjection: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let monitorProps = self?.scope.presentation.monitorPropsByEndpoint ?? [:]
                    dispatcher.enqueue { callbacks.oversightProjection(tabID, objectID, monitorProps) }
                },
                oversightPolicy: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.oversightPolicy(tabID, objectID) }
                },
                worktreeOperations: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.worktreeOperations(tabID, objectID) }
                },
                draftChanged: { [weak self] session, previousText in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.draftChanged(tabID, objectID, previousText) }
                },
                draftRestored: { [weak self] session, event in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.draftRestored(tabID, objectID, event) }
                },
                modelConfiguration: { [weak self] session, selection in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.modelConfiguration(tabID, objectID, selection) }
                },
                reasoningEffort: { [weak self] session in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let reasoningEffortRaw = session.selectedReasoningEffortRaw
                    dispatcher.enqueue { callbacks.reasoningEffort(tabID, objectID, reasoningEffortRaw) }
                },
                mcpControl: { [weak self] session, controlled in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.mcpControl(tabID, objectID, controlled) }
                },
                hydration: { [weak self] session, event in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let modelRaw = session.selectedModelRaw
                    let reasoningEffortRaw = session.selectedReasoningEffortRaw
                    dispatcher.enqueue {
                        callbacks.hydration(tabID, objectID, event, modelRaw, reasoningEffortRaw)
                    }
                },
                saveCommitted: { [weak self] session, receipt, count in
                    self?.w25_refreshSnapshotCache(for: session)
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    dispatcher.enqueue { callbacks.saveCommitted(tabID, objectID, receipt, count) }
                },
                isAvailable: { [weak self, weak session] in
                    guard let self, let session,
                          callbacks.isPresenterHostCurrent(),
                          !callbacks.hasDetachedClosingPresentation(),
                          scope.sessions[tabID] === session
                    else { return false }
                    guard let activation = workspaceActivation else { return true }
                    return !callbacks.hasPreparedForWindowClose()
                        && callbacks.isWindowPresentationCurrent(activation.key.owner.workspaceID)
                        && activation.owns(scope: scope, route: route)
                },
                admitsNewWork: { [weak self, weak session] in
                    guard let self, let session, !callbacks.hasPreparedForWindowClose() else { return false }
                    // A draining writer still receives terminal updates. It cannot start new work.
                    guard let activation = workspaceActivation, session.activeAgentSessionID != nil else { return true }
                    return (try? scope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)) != nil
                },
                isActivelyPresenting: { session in
                    callbacks.isActivelyPresenting(session.tabID)
                },
                canPublishActiveTranscriptBindings: { session in
                    callbacks.canPublishActiveTranscriptBindings(session.tabID, ObjectIdentifier(session))
                },
                codexSelection: { session in
                    let tabID = session.tabID
                    let objectID = ObjectIdentifier(session)
                    let modelRaw = session.selectedModelRaw
                    let reasoningEffortRaw = session.selectedReasoningEffortRaw
                    dispatcher.enqueue {
                        callbacks.codexSelection(tabID, objectID, modelRaw, reasoningEffortRaw)
                    }
                },
                sessionDisplayName: { session in
                    callbacks.sessionDisplayName(session.tabID)
                }
            )
            if let activation = workspaceActivation, let sessionID = session.activeAgentSessionID {
                guard callbacks.isWindowPresentationCurrent(activation.key.owner.workspaceID),
                      !scope.presentation.hasPresenter(for: session),
                      case let .unique(writer) = scope.resolveWriter(sessionID: sessionID),
                      writer.scope === scope, writer.session === session
                else { continue }
                let writerIdentity = writer.identity
                let expectedWorkspaceID = activation.key.owner.workspaceID
                if let attachment = scope.presentation.attachCurrent(
                    session,
                    sink: sink,
                    isDestinationCurrent: { [weak self, weak session] in
                        guard let self, let session,
                              callbacks.isPresenterHostCurrent(),
                              !callbacks.hasPreparedForWindowClose(),
                              !callbacks.hasDetachedClosingPresentation(),
                              scope.sessions[tabID] === session,
                              callbacks.isWindowPresentationCurrent(expectedWorkspaceID),
                              workspaceActivation?.owns(scope: scope, route: route) == true,
                              scope.holdsPresentationIncarnation(of: writerIdentity, session: session)
                        else { return false }
                        return true
                    },
                    seed: { session in
                        let seedSnapshot = W25RunPresentationSeed(
                            tabID: session.tabID,
                            sessionObjectID: ObjectIdentifier(session),
                            isActive: session.runState.isActive,
                            isMCPControlled: session.mcpControlContext != nil,
                            activeAgentRunStartedAt: session.activeAgentRunStartedAt
                        )
                        dispatcher.enqueue { callbacks.seed(seedSnapshot) }
                    }
                ) {
                    attachments[identity] = attachment
                }
            } else {
                attachments[identity] = scope.presentation.attach(session, sink: sink)
            }
        }
    }

    func w25_detachRunPresentation(
        toolsEnabled: Bool?
    ) {
        if let toolsEnabled {
            workspaceActivation?.recordDepartingWindow(toolsEnabled: toolsEnabled)
        }
        for attachment in w25Aux.runPresentationAttachments.values {
            scope.presentation.detach(attachment)
        }
        w25Aux.runPresentationAttachments.removeAll()
    }

    func w25_canNormalizeProviderAvailability(forTabID tabID: UUID?) -> Bool {
        scope.administration.canNormalizeProviderAvailability(forTabID: tabID)
    }

    func w25_applyProviderAvailabilityNormalization(
        tabID: UUID?,
        agent: AgentProviderKind,
        modelRaw: String
    ) {
        scope.administration.applyProviderAvailabilityNormalization(
            tabID: tabID,
            agent: agent,
            modelRaw: modelRaw,
            codexCoordinator: codexCoordinator
        )
    }

    func w25_normalizeCodexSelectionIfNeeded(
        tabID: UUID,
        preservingExplicitEffort: Bool
    ) async -> W25CodexSelectionSnapshot? {
        guard let session = scope.sessions[tabID], session.selectedAgent == .codexExec else {
            return nil
        }
        var updated: W25CodexSelectionSnapshot?
        codexCoordinator.normalizeCodexSelectionForSession(
            session,
            preservingExplicitEffort: preservingExplicitEffort
        ) { model, effort in
            updated = W25CodexSelectionSnapshot(modelRaw: model, reasoningEffortRaw: effort)
        }
        return updated
    }

    func w25_adoptDiscoveredACPPreferredModel(
        tabID: UUID?,
        agent: AgentProviderKind,
        preferredModelRaw: String
    ) async {
        scope.administration.adoptDiscoveredACPPreferredModel(
            tabID: tabID,
            agent: agent,
            preferredModelRaw: preferredModelRaw,
            codexCoordinator: codexCoordinator
        )
    }

    func w25_continueFreshAfterClaudeOverflow(tabID: UUID, expectedHoldID: UUID) async -> Bool {
        await scope.handoff.continueFreshAfterClaudeOverflow(
            tabID: tabID,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator
        )
    }

    func w25_continueFreshAfterClaudeOverflow(_ session: AgentTabSession, expectedHoldID: UUID) async -> Bool {
        await scope.handoff.continueFreshAfterClaudeOverflow(
            session,
            expectedHoldID: expectedHoldID,
            claudeCoordinator: claudeCoordinator
        )
    }

    // MARK: - Internal Helpers

    func w25_interactions(approvalStore: ApplyEditsApprovalStore) -> AgentSessionInteractionRuntime {
        let runtime = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        runtime.observer = codexCoordinator
        runtime.installClaudeCancellationCommands(claudeCoordinator)
        return runtime
    }

    func w25_runtimeWriter(
        sessionID: UUID,
        expectedWorkspaceID: UUID? = nil
    ) throws -> AgentSessionRuntimeStore.Writer? {
        switch AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID
        ) {
        case .unavailable(.absent): return nil
        case .unavailable, .conflicting: throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        case let .unique(writer): return writer
        }
    }

    func w25_runtimeCommand(
        sessionID: UUID,
        requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) throws -> AgentSessionRuntimeStore.Command? {
        guard let writer = try w25_runtimeWriter(sessionID: sessionID) else { return nil }
        guard writer.scope === scope else { throw AgentModeViewModel.PersistentBindingMutationError.staleTransition }
        return try writer.admitCommand(requirement).get()
    }

    func w25_admittedCommand(
        sessionID: UUID,
        expectedWorkspaceID: UUID? = nil
    ) -> AgentSessionRuntimeStore.Command? {
        guard case let .unique(writer) = scope.resolveWriter(
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID
        ),
            writer.scope === scope,
            case let .success(command) = writer.admitCommand()
        else { return nil }
        return command
    }

    func w25_claimExistingSessionMutation(
        command: AgentSessionRuntimeStore.Command,
        allowsPendingStartWithdrawal: Bool
    ) -> AgentSessionComposerSubmitClaim? {
        let session = command.writer.session
        guard command.writer.scope === scope,
              command.isCurrent,
              session.operationAdmissionFailureMessage == nil,
              !session.isComposerSubmissionInFlight,
              !session.isPreparingInitialWorktree,
              !session.isChangingExecutionLocation
        else { return nil }
        let target = AgentComposerSubmitTarget(
            tabID: session.tabID,
            route: .existingAgentSession,
            expectedSourceTabSessionIdentity: ObjectIdentifier(session),
            expectedSourceAgentSessionID: command.identity.sessionID,
            expectedPersistentBindingIdentity: session.persistentSessionBindingIdentity,
            expectedBindingTransitionGeneration: session.bindingTransitionGeneration,
            expectedRunState: session.runState,
            expectedRunID: session.runID,
            expectedRunAttemptID: session.activeRunAttemptID,
            expectedSubmissionToken: session.composerSubmissionToken,
            expectedInitialStartLocation: nil,
            expectedWriterIdentity: command.identity
        )
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: session.draftText
        )
        guard case let .claimed(claim) = scope.submissions.claim(
            attempt,
            command: command,
            presentationRejection: nil,
            foregroundDraftCarrier: nil,
            publishesPresentation: true,
            awaitsExecutor: false,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        ) else { return nil }
        return claim
    }
}
