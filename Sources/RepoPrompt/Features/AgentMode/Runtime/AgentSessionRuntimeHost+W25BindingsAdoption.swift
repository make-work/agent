import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore

extension AgentSessionRuntimeHost {
    // MARK: - Session Bindings, Creation, Rebind & Hydration

    func w25_makeSession(
        tabID: UUID,
        inheritSelectionFrom owner: AgentModeViewModel.ModelSelectionOwner? = nil,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selectedReasoningEffortRaw: String?,
        explicitSessionID: UUID?,
        indexEntry: AgentSessionIndexEntry?,
        draft: (text: String, attachments: [AgentFileAttachment], tags: [AgentTaggedFileAttachment])?,
        perfRecorder: any AgentModePerfRecording,
        coalescesDerivedRefresh: (@Sendable () -> Bool)? = nil
    ) -> AgentTabSession {
        #if DEBUG
            if let coalescesDerivedRefresh {
                scope.observation.coalescesDerivedRefresh = coalescesDerivedRefresh
            }
        #endif
        let newSession = scope.makeSession(tabID: tabID, perfRecorder: perfRecorder)
        if let owner, owner.host == ObjectIdentifier(self), let source = w25SettingTargetSync(owner) {
            newSession.selectedAgent = source.selectedAgent
            newSession.selectedModelRaw = source.selectedModelRaw
            newSession.selectedReasoningEffortRaw = source.selectedReasoningEffortRaw
        } else {
            newSession.selectedAgent = selectedAgent
            newSession.selectedModelRaw = selectedModelRaw
            newSession.selectedReasoningEffortRaw = selectedReasoningEffortRaw
        }
        newSession.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
        if let indexEntry {
            w25_seedUnhydratedSession(newSession, from: indexEntry)
        } else if explicitSessionID == nil, newSession.selectedAgent.usesClaudeTooling {
            newSession.selectedClaudeEffortRaw = newSession.selectedClaudeEffortRaw
                ?? providerBindingService.claudeEffortLevel(
                    forModelRaw: newSession.selectedModelRaw,
                    agentKind: newSession.selectedAgent
                ).rawValue
        }
        if let draft {
            newSession.draftText = draft.text
            newSession.pendingFileAttachments = draft.attachments
            newSession.pendingTaggedFileAttachments = draft.tags
        }
        return newSession
    }

    func w25_resolveOrCreateSession(
        tabID: UUID,
        explicitSessionID: UUID?,
        isForegroundDraft: Bool,
        createIfNeeded: Bool,
        hasCanonicalWorkspaceHostPreparation: Bool,
        isAwaitingWorkspaceAdoption: Bool,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selectedReasoningEffortRaw: String?,
        indexEntry: AgentSessionIndexEntry?,
        cachedLastUserMessageAt: Date?,
        tabLastModified: Date?,
        pendingDraft: (text: String, attachments: [AgentFileAttachment], tags: [AgentTaggedFileAttachment])?,
        approvalStore: ApplyEditsApprovalStore,
        perfRecorder: any AgentModePerfRecording,
        coalescesDerivedRefresh: (@Sendable () -> Bool)? = nil,
        singleClaimWorkspaceID: UUID?
    ) -> (session: AgentTabSession, snapshot: W25TabSessionSnapshot, created: Bool)? {
        w25DrainPendingDraftOps()
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        if let existing = scope.sessions[tabID] {
            interactions.ensureApprovalSync(for: existing)
            let snapshot = w25_makeTabSessionSnapshot(existing)
            w25_refreshSnapshotCache(for: existing)
            return (existing, snapshot, false)
        }
        guard !hasCanonicalWorkspaceHostPreparation || !isAwaitingWorkspaceAdoption else {
            return nil
        }
        guard createIfNeeded || explicitSessionID != nil else {
            return nil
        }
        if let explicitSessionID, hasCanonicalWorkspaceHostPreparation {
            switch scope.resolveWriter(sessionID: explicitSessionID) {
            case .unavailable(.absent): break
            case .unique, .unavailable, .conflicting:
                return nil
            }
        }
        let pendingStoredDraft = scope.drafts.pendingTabDrafts.removeValue(forKey: tabID).map {
            ($0.text, $0.attachments, $0.tags)
        }
        let adoptedDraft = pendingStoredDraft ?? pendingDraft
        let newSession = w25_makeSession(
            tabID: tabID,
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            selectedReasoningEffortRaw: selectedReasoningEffortRaw,
            explicitSessionID: explicitSessionID,
            indexEntry: indexEntry,
            draft: adoptedDraft,
            perfRecorder: perfRecorder,
            coalescesDerivedRefresh: coalescesDerivedRefresh
        )
        if let explicitSessionID, scope.permitsBinding(explicitSessionID, on: newSession) {
            _ = newSession.beginPersistentBindingTransition()
            newSession.installPersistentSessionBinding(.init(
                tabID: tabID,
                sessionID: explicitSessionID,
                workspaceID: singleClaimWorkspaceID
            ))
        }
        if newSession.activeAgentSessionID == nil {
            newSession.initializeUnboundConversation(isForegroundDraft: isForegroundDraft)
        } else {
            if let cachedLastUserMessageAt { newSession.lastUserMessageAt = cachedLastUserMessageAt }
            if let tabLastModified { newSession.lastActivityAt = tabLastModified }
        }
        scope.installSession(newSession)
        scope.drafts.takeUnsentText(for: newSession)
        interactions.ensureApprovalSync(for: newSession)
        w25_installRestorationRecoveryObserverSync(on: newSession)
        let snapshot = w25_notifySessionChanged(tabID: tabID) ?? w25_makeTabSessionSnapshot(newSession)
        return (newSession, snapshot, true)
    }

    func w25_activateTabSession(
        tabID: UUID,
        explicitSessionID: UUID?,
        isForegroundDraft: Bool,
        createIfNeeded: Bool,
        hasCanonicalWorkspaceHostPreparation: Bool,
        isAwaitingWorkspaceAdoption: Bool,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selectedReasoningEffortRaw: String?,
        indexEntry: AgentSessionIndexEntry?,
        cachedLastUserMessageAt: Date?,
        tabLastModified: Date?,
        approvalStore: ApplyEditsApprovalStore,
        perfRecorder: any AgentModePerfRecording,
        singleClaimWorkspaceID: UUID?
    ) -> W25TabActivationResult {
        w25DrainPendingDraftOps()
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        let session: AgentTabSession
        if let existing = scope.sessions[tabID] {
            interactions.ensureApprovalSync(for: existing)
            session = existing
        } else {
            guard !hasCanonicalWorkspaceHostPreparation || !isAwaitingWorkspaceAdoption else {
                return .init(action: .unavailable)
            }
            let effectiveCreate = createIfNeeded || scope.drafts.hasUnshownText(for: tabID)
            guard effectiveCreate || explicitSessionID != nil else {
                return .init(action: .unavailable)
            }
            if let explicitSessionID, hasCanonicalWorkspaceHostPreparation {
                switch scope.resolveWriter(sessionID: explicitSessionID) {
                case .unavailable(.absent): break
                case .unique, .unavailable, .conflicting:
                    return .init(action: .unavailable)
                }
            }
            let newSession = scope.makeSession(tabID: tabID, perfRecorder: perfRecorder)
            newSession.selectedAgent = selectedAgent
            newSession.selectedModelRaw = selectedModelRaw
            newSession.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            newSession.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            if let indexEntry {
                w25_seedUnhydratedSession(newSession, from: indexEntry)
            } else if explicitSessionID == nil, newSession.selectedAgent.usesClaudeTooling {
                newSession.selectedClaudeEffortRaw = newSession.selectedClaudeEffortRaw
                    ?? providerBindingService.claudeEffortLevel(
                        forModelRaw: newSession.selectedModelRaw,
                        agentKind: newSession.selectedAgent
                    ).rawValue
            }
            if let draft = scope.drafts.pendingTabDrafts.removeValue(forKey: tabID) {
                newSession.draftText = draft.text
                newSession.pendingFileAttachments = draft.attachments
                newSession.pendingTaggedFileAttachments = draft.tags
            }
            if let explicitSessionID, scope.permitsBinding(explicitSessionID, on: newSession) {
                _ = newSession.beginPersistentBindingTransition()
                newSession.installPersistentSessionBinding(.init(
                    tabID: tabID,
                    sessionID: explicitSessionID,
                    workspaceID: singleClaimWorkspaceID
                ))
            }
            if newSession.activeAgentSessionID == nil {
                newSession.initializeUnboundConversation(isForegroundDraft: isForegroundDraft)
            } else {
                if let cachedLastUserMessageAt { newSession.lastUserMessageAt = cachedLastUserMessageAt }
                if let tabLastModified { newSession.lastActivityAt = tabLastModified }
            }
            scope.installSession(newSession)
            scope.drafts.takeUnsentText(for: newSession)
            interactions.ensureApprovalSync(for: newSession)
            w25_installRestorationRecoveryObserverSync(on: newSession)
            _ = w25_notifySessionChanged(tabID: tabID)
            session = newSession
        }

        let snapshot = w25_makeTabSessionSnapshot(session)
        if session.hasLoadedPersistedState {
            return .init(action: .ready(snapshot))
        }
        return .init(action: .needsDiskLoad(snapshot))
    }

    private func w25_seedUnhydratedSession(_ session: AgentTabSession, from indexEntry: AgentSessionIndexEntry) {
        let normalizedSelection = AgentModelCatalog.normalizePersistedSelection(
            agentRaw: indexEntry.agentKindRaw,
            modelRaw: indexEntry.agentModelRaw
        )
        session.selectedAgent = normalizedSelection.agent
        session.selectedModelRaw = normalizedSelection.modelRaw
        session.selectedReasoningEffortRaw = indexEntry.agentReasoningEffortRaw
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? indexEntry.agentReasoningEffortRaw : nil
        session.acpModelParameterSelections = indexEntry.acpModelParameterSelections
        session.createdByOverseerSessionID = indexEntry.createdByOverseerSessionID
        session.organizationalParentID = indexEntry.organizationalParentID
        session.delegationScopeID = indexEntry.delegationScopeID
        session.autoEditEnabled = indexEntry.autoEditEnabled
        session.oversight.autoWakeOnUpdates = indexEntry.autoWakeOnOversightUpdates
        session.oversight.autoWakeTargetSessionIDs = indexEntry.agentSessionLinkAutoWakeTargetSessionIDs
        session.oversight.routineWakeIntervalEnabled = indexEntry.routineWakeIntervalEnabled
        session.oversight.routineWakeIntervalSeconds = AgentSessionLinkRoutineWakeInterval.normalized(indexEntry.routineWakeIntervalSeconds)
        session.oversight.periodicIdleWakeEnabled = indexEntry.periodicIdleWakeEnabled
        session.oversight.periodicIdleWakeAllowsStandalone = false
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(indexEntry.periodicIdleWakeIntervalSeconds)
    }

    private func w25_installRestorationRecoveryObserverSync(on session: AgentTabSession) {
        session.syncRestorationRecoveryNoticeBaseline()
        let aux = w25Aux
        let initialNotice = session.restorationRecoveryNotice
        let initialTabID = session.tabID
        if let callback = aux.presentationCallbacks?.onRestorationNoticeChanged {
            Task { await callback(initialTabID, initialNotice) }
        }
        session.onRestorationRecoveryNoticeChanged = { [weak self, weak aux] updated in
            guard let self, scope.sessions[updated.tabID] === updated else { return }
            let tabID = updated.tabID
            let notice = updated.restorationRecoveryNotice
            if let callback = aux?.presentationCallbacks?.onRestorationNoticeChanged {
                Task { await callback(tabID, notice) }
            }
        }
    }

    func w25_installRestorationRecoveryObserver(tabID: UUID) async -> AgentSessionRestorationRecoveryNotice? {
        guard let session = scope.sessions[tabID] else { return nil }
        w25_installRestorationRecoveryObserverSync(on: session)
        return session.restorationRecoveryNotice
    }

    func w25_clearRestorationRecoveryObserver(tabID: UUID) async {
        scope.sessions[tabID]?.onRestorationRecoveryNoticeChanged = nil
    }

    func w25_reconnectActiveNativeSessionIfNeeded(tabID: UUID) async -> W25ReconnectNeeds {
        guard let session = scope.sessions[tabID],
              session.operationAdmissionFailureMessage == nil,
              session.runState.isActive
        else { return .init(needsCodexReconnect: false, needsClaudeReconnect: false) }
        if session.selectedAgent == .codexExec {
            await codexCoordinator.ensureCodexNativeSession(session: session)
            return .init(needsCodexReconnect: true, needsClaudeReconnect: false)
        }
        if session.selectedAgent.usesClaudeNativeRuntime {
            return .init(needsCodexReconnect: false, needsClaudeReconnect: true)
        }
        return .init(needsCodexReconnect: false, needsClaudeReconnect: false)
    }

    func w25_applyTranscriptAutoFollowArmingState(
        _ state: AgentTranscriptAutoFollowArmingState,
        tabID: UUID
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              session.transcriptAutoFollowArmingState != state
        else { return false }
        session.transcriptAutoFollowArmingState = state
        return true
    }

    func w25_cancelPersistedLoad(tabID: UUID) async {
        guard let session = scope.sessions[tabID] else { return }
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
    }

    func w25_markSessionAsFreshlyCreated(tabID: UUID) async -> Bool {
        guard let session = scope.sessions[tabID],
              case .creating = session.qualifiedRestorationReadiness
        else { return false }
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
        session.hasLoadedPersistedState = true
        session.lastActivityAt = Date()
        session.lastUserMessageAt = nil
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.ownedSubagentOf = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        session.worktreeBindings = []
        session.worktreeMergeOperations = []
        scope.noteDirectoryStateChanged(for: session)
        _ = w25_notifySessionChanged(tabID: tabID)
        return true
    }

    func w25_teardownApprovalSync(tabID: UUID, approvalStore: ApplyEditsApprovalStore, cleanupScope: Bool) async {
        guard let session = scope.sessions[tabID] else { return }
        await scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .teardownApprovalSync(for: session, cleanupScope: cleanupScope)
    }

    func w25_recordTurnUserAnchor(tabID: UUID, userItem: AgentChatItem) async -> AgentTurnUserAnchorRollbackState? {
        guard let session = scope.sessions[tabID] else { return nil }
        return scope.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
    }

    func w25_rollbackTurnUserAnchor(_ rollback: AgentTurnUserAnchorRollbackState, tabID: UUID) async {
        guard let session = scope.sessions[tabID] else { return }
        scope.turnTiming.rollbackAgentTurnUserAnchor(rollback, session: session)
    }

    func w25_prepareSidebarOversightSession(
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        windowID: Int,
        lookupSingleClaimWorkspaceID: @escaping @Sendable (UUID) async -> UUID?
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              session.activeAgentSessionID == nil,
              session.hasLoadedPersistedState,
              session.persistedLoadTask == nil,
              !session.bindingTransitionInProgress,
              session.activeRunOwnership == nil,
              !session.runState.isActive,
              session.mcpControlContext == nil,
              !session.hasBindingBlockingInteraction,
              !session.isDirty,
              AgentSessionLinkRuntimeBridge.shared.canPrepareSidebarSession(.init(
                  windowID: windowID, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
              )),
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              scope.permitsBinding(sessionID, on: session)
        else { return false }
        let bindingWorkspaceID = await lookupSingleClaimWorkspaceID(tabID)
        _ = session.beginPersistentBindingTransition()
        session.installPersistentSessionBinding(.init(
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: bindingWorkspaceID
        ))
        _ = w25_notifySessionChanged(tabID: tabID)
        return true
    }

    func w25_prepareSessionForRunStart(
        tabID: UUID,
        explicitSessionID: UUID?,
        lookupSingleClaimWorkspaceID: @escaping @Sendable (UUID) async -> UUID?
    ) async -> W25RunStartPrepResult {
        guard let session = scope.sessions[tabID] else {
            return .init(needsDiskLoad: false, activeSessionID: nil)
        }
        if session.activeAgentSessionID == nil,
           let explicitSessionID,
           scope.permitsBinding(explicitSessionID, on: session)
        {
            let claimWorkspaceID = await lookupSingleClaimWorkspaceID(tabID)
            _ = session.beginPersistentBindingTransition()
            session.installPersistentSessionBinding(.init(
                tabID: tabID,
                sessionID: explicitSessionID,
                workspaceID: claimWorkspaceID
            ))
            _ = w25_notifySessionChanged(tabID: tabID)
        }
        guard let boundID = session.activeAgentSessionID else {
            return .init(needsDiskLoad: false, activeSessionID: nil)
        }
        return .init(needsDiskLoad: !session.hasLoadedPersistedState, activeSessionID: boundID)
    }

    func w25_installPersistentSessionBinding(
        tabID: UUID,
        explicitSession: AgentTabSession? = nil,
        expectedMembership: AgentSessionRuntimeStore.Membership? = nil,
        sessionID: UUID?,
        compareAndSetWorkspaceID: UUID?,
        invalidateAsyncWork: Bool,
        requiresHydration: Bool = false,
        freshCreationWorkspaceID: UUID?,
        freshCreation: AgentSessionCreationClaim? = nil,
        approvalStore: ApplyEditsApprovalStore,
        hasPreparedRuntimeForRequested: Bool,
        readWorkspaceSessionID: @escaping @Sendable (UUID, UUID) async -> UUID?,
        compareAndSetWorkspaceSessionID: @escaping @Sendable (UUID?, UUID?, UUID, UUID) async -> Bool,
        lookupSingleClaimWorkspaceID: @escaping @Sendable (UUID) async -> UUID?,
        cleanupRetiredClaudeRun: @escaping @Sendable (UUID?, UUID) async -> Void
    ) async -> W25BindingInstallResult {
        guard let session = explicitSession ?? scope.sessions[tabID] else {
            return .init(binding: nil, previousSessionID: nil, creationHandle: nil, snapshot: nil)
        }
        /// A first save belongs to the unbound incarnation that requested it, even if the
        /// workspace publishes a replacement with the same tab ID during the actor hop.
        func stillOwnsDraft() -> Bool {
            guard let expectedMembership else { return true }
            return expectedMembership.permitsBindingPreparation && session.activeAgentSessionID == nil
                && scope.membership(of: session)?.identity == expectedMembership.identity
        }
        guard stillOwnsDraft() else {
            return .init(binding: nil, previousSessionID: nil, creationHandle: nil, snapshot: nil)
        }
        let effectiveFreshCreationWorkspaceID = freshCreation?.workspaceID ?? freshCreationWorkspaceID
        if let effectiveFreshCreationWorkspaceID, let compareAndSetWorkspaceID,
           effectiveFreshCreationWorkspaceID != compareAndSetWorkspaceID
        {
            return .init(binding: nil, previousSessionID: session.activeAgentSessionID, creationHandle: nil, snapshot: nil)
        }
        let resolvedFreshCreation: AgentSessionCreationClaim? = freshCreation ?? freshCreationWorkspaceID.map {
            AgentSessionCreationClaim(workspaceID: $0)
        }
        let targetSessionID = resolvedFreshCreation?.sessionID ?? sessionID
        if let targetSessionID, !scope.permitsBinding(targetSessionID, on: session) {
            return .init(binding: nil, previousSessionID: session.activeAgentSessionID, creationHandle: nil, snapshot: nil)
        }
        if targetSessionID != nil, hasPreparedRuntimeForRequested {
            return .init(binding: nil, previousSessionID: session.activeAgentSessionID, creationHandle: nil, snapshot: nil)
        }
        var qualifiesUnscopedBinding = false
        if resolvedFreshCreation == nil, session.activeAgentSessionID == targetSessionID {
            guard let workspaceID = compareAndSetWorkspaceID,
                  let binding = session.persistentSessionBindingIdentity
            else {
                return .init(
                    binding: session.persistentSessionBindingIdentity,
                    previousSessionID: session.activeAgentSessionID,
                    creationHandle: nil,
                    snapshot: w25_makeTabSessionSnapshot(session)
                )
            }
            if let boundWorkspaceID = binding.workspaceID {
                return .init(
                    binding: boundWorkspaceID == workspaceID ? binding : nil,
                    previousSessionID: session.activeAgentSessionID,
                    creationHandle: nil,
                    snapshot: w25_makeTabSessionSnapshot(session)
                )
            }
            let currentWorkspaceID = await readWorkspaceSessionID(tabID, workspaceID)
            guard !session.bindingTransitionInProgress, !session.isDirty,
                  !session.qualifiedRestorationReadiness.isCreating,
                  session.activeRunOwnership == nil, !session.runState.isActive,
                  session.mcpControlContext == nil, !session.hasBindingBlockingInteraction,
                  !scope.saveQueue.inFlightSessionIDs.contains(binding.sessionID),
                  currentWorkspaceID == binding.sessionID
            else {
                return .init(binding: nil, previousSessionID: session.activeAgentSessionID, creationHandle: nil, snapshot: nil)
            }
            qualifiesUnscopedBinding = true
        }
        if let owner = session.oracleBackgroundOwner {
            _ = scope.interactions(routeID: routeID, approvalStore: approvalStore).closeOracleBackground(for: session)
            guard OracleBackgroundInvocationRegistry.shared.isDrained(owner) else {
                return .init(binding: nil, previousSessionID: session.activeAgentSessionID, creationHandle: nil, snapshot: nil)
            }
            session.oracleBackgroundOwner = nil
            session.oracleBackgroundDrain = nil
            session.oracleBackgroundAwareness.resetContext()
        }
        let previousSessionID = session.activeAgentSessionID
        let previousBinding = session.persistentSessionBindingIdentity
        let previousGeneration = session.bindingTransitionGeneration
        let replacing = previousSessionID != nil && previousSessionID != targetSessionID
        let hadRecovery = !session.composerState.recoveredQueue.isEmpty
            || (session.bindingTransitionInProgress && session.bindingRestoration.beganWithRecoveredInput)
        func recoveryNeedsSave() -> Bool {
            guard replacing else { return false }
            w25DrainPendingDraftOps()
            return session.isDirty && (hadRecovery || !session.composerState.recoveredQueue.isEmpty)
        }
        var deferredCreationWorkspaceID: UUID?
        if let workspaceID = compareAndSetWorkspaceID {
            let currentWorkspaceSessionID = await readWorkspaceSessionID(tabID, workspaceID)
            guard stillOwnsDraft(), currentWorkspaceSessionID == previousSessionID, !recoveryNeedsSave() else {
                return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
            }
            if resolvedFreshCreation != nil {
                guard previousSessionID == nil, session.persistentSessionBindingIdentity == previousBinding,
                      session.bindingTransitionGeneration == previousGeneration, !session.bindingTransitionInProgress
                else {
                    return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
                }
                deferredCreationWorkspaceID = workspaceID
            } else {
                let updated = await compareAndSetWorkspaceSessionID(previousSessionID, targetSessionID, tabID, workspaceID)
                guard updated else {
                    return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
                }
            }
        }
        // A route already owns a transition. Keep its generation intact until the final
        // workspace hop succeeds so a refusal can restore the original chat's readiness.
        let previousReadiness = session.qualifiedRestorationReadiness
        let beganHere = !session.bindingTransitionInProgress && compareAndSetWorkspaceID == nil && resolvedFreshCreation == nil
        if beganHere { _ = session.beginPersistentBindingTransition() }
        let transition = session.persistentBindingTransitionToken()
        let bindingWorkspaceID: UUID? = if let compareAndSetWorkspaceID {
            compareAndSetWorkspaceID
        } else if let resolvedFreshCreation {
            resolvedFreshCreation.workspaceID
        } else {
            await lookupSingleClaimWorkspaceID(tabID)
        }
        if recoveryNeedsSave() {
            if let workspaceID = compareAndSetWorkspaceID, session.persistentSessionBindingIdentity == previousBinding,
               session.bindingTransitionGeneration == previousGeneration {
                _ = await compareAndSetWorkspaceSessionID(targetSessionID, previousSessionID, tabID, workspaceID)
            }
            if beganHere, transition.matches(session) {
                session.finishPersistentBindingTransition(generation: transition.transitionGeneration)
                session.restoreReadinessAfterRefusedTransition(previousReadiness, expectedTransition: transition)
                if session.permitsBoundOperationAndSave { scope.persistence.scheduleSave(for: session) }
            }
            return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
        }
        if session.claudeController != nil {
            let retiredRunID = session.runID
            claudeCoordinator.prepareForConversationResetSync(session)
            if let retiredRunID {
                Task { await cleanupRetiredClaudeRun(previousSessionID, retiredRunID) }
            }
        }
        if invalidateAsyncWork {
            session.persistedLoadTask?.cancel()
            session.persistedLoadTask = nil
        }
        if !beganHere { _ = session.beginPersistentBindingTransition() }
        if requiresHydration { session.hasLoadedPersistedState = false }
        let binding = targetSessionID.map {
            AgentPersistentSessionBindingIdentity(tabID: tabID, sessionID: $0, workspaceID: bindingWorkspaceID)
        }
        session.installPersistentSessionBinding(binding)
        if qualifiesUnscopedBinding { session.hasLoadedPersistedState = false }
        var creationHandle: AgentSessionCreationHandle?
        if let resolvedFreshCreation {
            creationHandle = session.acceptFreshCreation(resolvedFreshCreation, workspaceID: resolvedFreshCreation.workspaceID)
        }
        if let workspaceID = deferredCreationWorkspaceID {
            let installedGeneration = session.bindingTransitionGeneration
            let committed: Bool = if creationHandle != nil {
                await compareAndSetWorkspaceSessionID(previousSessionID, targetSessionID, tabID, workspaceID)
            } else {
                false
            }
            guard session.persistentSessionBindingIdentity == binding,
                  session.bindingTransitionGeneration == installedGeneration
            else {
                return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
            }
            guard committed else {
                session.installPersistentSessionBinding(previousBinding)
                return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
            }
        }
        if let current = scope.sessions[tabID], current !== session {
            return .init(binding: nil, previousSessionID: previousSessionID, creationHandle: nil, snapshot: nil)
        }
        let snapshot: W25TabSessionSnapshot = if scope.sessions[tabID] === session {
            w25_notifySessionChanged(tabID: tabID) ?? w25_makeTabSessionSnapshot(session)
        } else {
            w25_makeTabSessionSnapshot(session)
        }
        return .init(
            binding: binding,
            previousSessionID: previousSessionID,
            creationHandle: creationHandle,
            snapshot: snapshot
        )
    }

    func w25_removeSession(tabID: UUID, matching original: AgentTabSession? = nil) async {
        if let original, scope.sessions[tabID] !== original { return }
        scope.removeSession(tabID: tabID)
        _ = w25_notifySessionChanged(tabID: tabID)
    }

    func w25_clearAllSessions() async {
        scope.removeAllSessions()
        w25_notifySessionsChanged()
    }

    func w25_noteLinkCandidateReadinessChanged() async {
        AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
    }

    func w25_takeUnsentText(tabID: UUID) async {
        guard let session = scope.sessions[tabID] else { return }
        scope.drafts.takeUnsentText(for: session)
    }

    func w25_cancelAllWorkspaceSwitchBackgroundCleanup() async {
        workspaceSwitchCleanup.cancelAllBackgroundCleanup()
    }

    func w25_configureCodexRuntime(
        _ coordinator: CodexAgentModeCoordinator,
        routeID: Int,
        approvalStore: ApplyEditsApprovalStore,
        mcpServerEnabler: @escaping AgentRunExecutionContracts.MCPServerEnabler
    ) async {
        guard let links = scope.linkExecution else { return }
        installCodexRuntime(
            coordinator,
            routeID: routeID,
            approvalStore: approvalStore,
            links: links,
            mcpServerEnabler: mcpServerEnabler
        )
    }

    func w25_hasPreparedRuntime(
        _ owners: any PreparedAgentSessionRuntimeRegistry,
        sessionID: UUID
    ) async -> Bool {
        owners.hasPreparedRuntime(sessionID)
    }

    func w25_claimPreparedRuntimeVisit(
        _ owners: any PreparedAgentSessionRuntimeRegistry,
        sessionID: UUID
    ) async -> Bool {
        owners.claimPreparedRuntimeVisit(sessionID)
    }

    func w25_finishPreparedRuntimeVisit(
        _ owners: any PreparedAgentSessionRuntimeRegistry,
        sessionID: UUID
    ) async {
        owners.finishPreparedRuntimeVisit(sessionID)
    }

    func w25_isRuntimeVisitIntentCurrent(
        _ owners: any PreparedAgentSessionRuntimeRegistry,
        sessionID: UUID,
        intent: UUID
    ) async -> Bool {
        owners.isRuntimeVisitIntentCurrent(sessionID, intent: intent)
    }

    func w25_queuePreparedRuntimeVisit(
        _ owners: any PreparedAgentSessionRuntimeRegistry,
        sessionID: UUID,
        intent: UUID?,
        resume: @escaping @Sendable () async -> Void
    ) async {
        owners.queuePreparedRuntimeVisit(sessionID, intent: intent) {
            Task { await resume() }
        }
    }

    func w25_hasWorkspaceActivation() async -> Bool {
        workspaceActivation != nil
    }

    func w25_persistentBindingTransitionIsCurrent(
        _ token: AgentPersistentBindingTransitionToken,
        expectedMembership: AgentSessionRuntimeStore.MembershipIdentity? = nil
    ) async -> Bool {
        guard let session = scope.sessions[token.tabID], token.matches(session) else { return false }
        if let expectedMembership {
            guard !scope.isRetiring, scope.holds(expectedMembership, for: session) else { return false }
        }
        return true
    }

    // MARK: - Workspace Adoption & Compose Tab Removal

    func w25_resolveWorkspaceExecutionDestination(
        workspaceID: UUID,
        orderedTabs: [(tabID: UUID, sessionID: UUID, isActiveTab: Bool)]
    ) async -> W25WorkspaceExecutionDestination {
        guard !orderedTabs.isEmpty else { return .init(kind: .unowned) }
        var uniqueRetained: (identity: AgentSessionRuntimeStore.WriterIdentity, host: AgentSessionRuntimeHost)?
        for candidate in orderedTabs {
            switch scope.resolveWriter(sessionID: candidate.sessionID, expectedWorkspaceID: workspaceID) {
            case .unavailable(.absent):
                continue
            case .unavailable, .conflicting:
                if candidate.isActiveTab { return .init(kind: .blocked) }
                continue
            case let .unique(writer):
                guard let host = writer.scope.executableHost, host.route.identity.kind == .independent else {
                    if writer.scope === scope { continue }
                    if candidate.isActiveTab { return .init(kind: .blocked) }
                    continue
                }
                guard let activation = host.workspaceActivation,
                      activation.key.owner.workspaceID == workspaceID
                else {
                    if candidate.isActiveTab { return .init(kind: .blocked) }
                    continue
                }
                let pinnedSessionID = activation.retainedCarrierSessionID
                if !candidate.isActiveTab, pinnedSessionID != nil { continue }
                let session = writer.session
                let readiness = session.qualifiedRestorationReadiness
                let canPresentRecovery = !session.bindingTransitionInProgress
                    && !session.runState.isActive && session.activeRunOwnership == nil
                    && (readiness.isInterrupted || readiness.terminalFailure != nil)
                guard writer.binding.tabID == candidate.tabID, writer.isCurrent,
                      pinnedSessionID == nil || pinnedSessionID == candidate.sessionID,
                      !host.scope.isRetiring, activation.owns(scope: host.scope, route: host.route),
                      host.route.hasCurrentModelCatalogRoute
                else { return .init(kind: .blocked) }
                if host !== self,
                   host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
                {
                    continue
                }
                guard (session.hasLoadedPersistedState && session.permitsBoundOperationAndSave) || canPresentRecovery
                else { return .init(kind: .blocked) }
                if pinnedSessionID != nil, !canPresentRecovery { continue }
                if candidate.isActiveTab {
                    return .init(kind: .retained(writerIdentity: writer.identity, host: host))
                }
                if let existing = uniqueRetained {
                    if existing.host !== host { return .init(kind: .unowned) }
                } else {
                    uniqueRetained = (writer.identity, host)
                }
            }
        }
        if let uniqueRetained {
            return .init(kind: .retained(writerIdentity: uniqueRetained.identity, host: uniqueRetained.host))
        }
        return .init(kind: .unowned)
    }

    func w25_checkDestinationHostCurrency(
        destination: AgentSessionRuntimeHost,
        owner: AgentModeViewModel.SessionIndexOwner,
        retainedWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?,
        workspaceID: UUID,
        orderedTabs: [(tabID: UUID, sessionID: UUID, isActiveTab: Bool)]
    ) async -> Bool {
        if let retainedWriterIdentity {
            let resolved = await w25_resolveWorkspaceExecutionDestination(workspaceID: workspaceID, orderedTabs: orderedTabs)
            guard case let .retained(currentIdentity, currentHost) = resolved.kind else { return false }
            return currentHost === destination && currentIdentity == retainedWriterIdentity
        }
        let resolved = await w25_resolveWorkspaceExecutionDestination(workspaceID: workspaceID, orderedTabs: orderedTabs)
        guard case .unowned = resolved.kind else { return false }
        return destination.workspaceActivation?.key.owner == owner
            && destination.workspaceActivation?.isPresenterCurrent == true
            && destination.route.hasCurrentModelCatalogRoute
            && destination.scope.sessions.isEmpty
            && !destination.scope.isRetiring
            && destination.scope.execution != nil
            && destination.scope.installedInteractions != nil
            && destination.scope.persistence.composition != nil
    }

    func w25_abandonPreparedDestination() async {
        beginRetirement().startIfNeeded()
    }

    func w25_teardownLegacyScopeForWorkspaceSwitch(
        preservesDrafts: Bool,
        currentWorkspaceTabIDs: [UUID],
        boundSessionIDsByTabID: [UUID: UUID],
        approvalStore: ApplyEditsApprovalStore,
        adoptionIsCurrent: @escaping @Sendable () async -> Bool,
        cancelActiveRunForTab: @escaping @Sendable (UUID) async -> Void
    ) async -> W25WorkspaceSwitchTeardownResult? {
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        let oracleDrains = scope.sessions.values.compactMap { interactions.closeOracleBackground(for: $0) }
        for drain in oracleDrains {
            await drain.value
        }
        guard await adoptionIsCurrent() else { return nil }

        var preparedContexts: [WorkspaceSwitchSessionDiscardContext] = []
        for session in scope.sessions.values {
            let context = WorkspaceSwitchSessionDiscardContext(
                tabID: session.tabID,
                session: session,
                boundSessionID: boundSessionIDsByTabID[session.tabID] ?? session.activeAgentSessionID,
                preparedRunID: session.runID
            )
            session.persistedLoadTask?.cancel()
            session.persistedLoadTask = nil
            session.cancelEphemeralRuntimeState()
            scope.stream.clearPendingAssistantDelta(session)
            interactions.cancelPendingQuestion(for: session)
            interactions.cancelPendingApproval(for: session)
            AgentSessionInteractionRuntime.reconcileInteractiveRunState(session)
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
            if let runID = session.runID {
                _ = runToolCanceller(runID, "workspace_switch")
            }
            preparedContexts.append(context)
        }

        let activeTabIDs = scope.sessions.values.filter(\.runState.isActive).map(\.tabID)
        for tabID in activeTabIDs {
            guard await adoptionIsCurrent() else { return nil }
            guard scope.sessions[tabID] != nil else { continue }
            await cancelActiveRunForTab(tabID)
        }
        guard await adoptionIsCurrent() else { return nil }

        var retryDrafts: [UUID: AgentQueuedDraft] = [:]
        if preservesDrafts {
            for tabID in currentWorkspaceTabIDs {
                if let session = scope.sessions[tabID] {
                    retryDrafts[tabID] = AgentQueuedDraft(
                        text: session.draftText, attachments: session.pendingFileAttachments,
                        tags: session.pendingTaggedFileAttachments, workflow: nil
                    )
                } else if let pending = scope.drafts.pendingTabDrafts[tabID] {
                    retryDrafts[tabID] = pending
                }
            }
        }

        var contextsBySessionIdentity: [ObjectIdentifier: WorkspaceSwitchSessionDiscardContext] = [:]
        for context in preparedContexts {
            contextsBySessionIdentity[ObjectIdentifier(context.session)] = context
        }
        var cleanupTargets: [WorkspaceSwitchSessionCleanupTarget] = []
        var finalizedIdentities = Set<ObjectIdentifier>()

        func finalize(_ context: WorkspaceSwitchSessionDiscardContext) -> WorkspaceSwitchSessionCleanupTarget {
            let session = context.session
            var runIDs: [UUID] = []
            if let preparedRunID = context.preparedRunID { runIDs.append(preparedRunID) }
            if let currentRunID = session.runID, !runIDs.contains(currentRunID) { runIDs.append(currentRunID) }
            let detachedClaude = claudeCoordinator.detachForWorkspaceSwitchFinalizeSync(session)
            let detachedCodex = codexCoordinator.detachForWorkspaceSwitchFinalizeSync(session, runIDs: runIDs)
            let provider = session.provider
            session.provider = nil
            session.acpSteeringFlushTask?.cancel()
            session.acpSteeringFlushTask = nil
            session.acpSteeringFlushID = nil
            session.settlePendingManagedACPSteeringAsNotAccepted()
            session.pendingACPSteeringInstructions.removeAll()
            let acpController = session.acpController
            session.acpController = nil
            AgentModeProcessRunIdentity.clearProcessRunID(for: session)
            return WorkspaceSwitchSessionCleanupTarget(
                tabID: context.tabID,
                session: session,
                boundSessionID: context.boundSessionID,
                runIDs: runIDs,
                provider: provider,
                acpController: acpController,
                detachedClaude: detachedClaude,
                detachedCodex: detachedCodex
            )
        }

        let removedTabIDs = Array(scope.sessions.keys)
        for session in scope.sessions.values {
            let identity = ObjectIdentifier(session)
            let context = contextsBySessionIdentity[identity] ?? WorkspaceSwitchSessionDiscardContext(
                tabID: session.tabID,
                session: session,
                boundSessionID: boundSessionIDsByTabID[session.tabID] ?? session.activeAgentSessionID,
                preparedRunID: session.runID
            )
            cleanupTargets.append(finalize(context))
            finalizedIdentities.insert(identity)
        }
        for context in preparedContexts where !finalizedIdentities.contains(ObjectIdentifier(context.session)) {
            cleanupTargets.append(finalize(context))
            finalizedIdentities.insert(ObjectIdentifier(context.session))
        }

        claudeCoordinator.detachAllClaudeToolTrackingHandlersForWorkspaceSwitch()
        codexCoordinator.stop()
        claudeCoordinator.stop()
        scope.drafts.pendingTabDrafts = retryDrafts
        scope.removeAllSessions()
        scope.drafts.ledger.removeAll()
        workspaceSwitchCleanup.scheduleBackgroundCleanup(targets: cleanupTargets, reason: "workspace_switch")

        return W25WorkspaceSwitchTeardownResult(
            boundSessionIDsToRelease: Array(Set(cleanupTargets.compactMap(\.boundSessionID))),
            retryDraftsByTabID: retryDrafts,
            tabIDsRemoved: removedTabIDs
        )
    }

    func w25_finalizeDepartingOriginHost(
        newWorkspaceID: UUID?,
        isDeletingWorkspace: @escaping @Sendable (UUID) async -> Bool
    ) async -> W25DepartingOriginSummary {
        let isPreservable = route.identity.kind == .independent
            && !scope.isRetiring
            && workspaceActivation?.owns(scope: scope, route: route) == true
        if isPreservable {
            scope.retainExecutableHost()
            lastPresentedAt = Date()
        }
        let departingWorkspaceID = workspaceActivation?.key.owner.workspaceID
        let isDeletingDeparting: Bool = if let departingWorkspaceID {
            await isDeletingWorkspace(departingWorkspaceID)
        } else {
            false
        }
        let hasOtherPresenter = scope.sessions.values.contains { scope.presentation.hasPresenter(for: $0) }
        let shouldPause = departingWorkspaceID != nil
            && departingWorkspaceID != newWorkspaceID
            && !scope.isRetiring
            && !isDeletingDeparting
            && !hasOtherPresenter
        return W25DepartingOriginSummary(
            routeID: routeID,
            departingWorkspaceID: departingWorkspaceID,
            shouldPauseOversight: shouldPause,
            wasPreservable: isPreservable
        )
    }

    /// The editor can already show one of this host's tabs, but it has loaded from the previous host. What was typed
    /// there goes below the text saved here. Where the two differ, the editor has to load again before it can save.
    func w25MoveDrafts(_ typedTexts: [UUID: String], of tabIDs: Set<UUID>, from outgoing: AgentSessionRuntimeHost) {
        for tabID in tabIDs {
            scope.drafts.ledger.continueCount(tabID: tabID, after: outgoing.scope.drafts.ledger)
            outgoing.scope.drafts.movePendingAttachments(for: tabID, to: scope.drafts)
        }
        for tabID in Set(scope.sessions.keys).union(scope.drafts.pendingTabDrafts.keys).union(typedTexts.keys) {
            let saved = scope.drafts.text(for: tabID), typed = typedTexts[tabID] ?? ""
            // A different editor can type the same prefix without ever loading this draft.
            // Keep its input as a separate suffix so replacing it cannot erase the saved text.
            let continued = saved.isEmpty || (outgoing.scope.drafts === scope.drafts && typed.hasPrefix(saved))
            let text = continued ? typed : AgentComposerDraftRestorationReducer.compose(restoredText: saved, above: typed)
            if text != saved { scope.drafts.write(tabID: tabID, text: text) }
            // What came back unseen is in the text already.
            if text != typed || scope.drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty == false {
                scope.drafts.ledger.retireRecovery(tabID: tabID)
            }
        }
    }

    /// The move put `moved` at the end of `text`. What the user made of it meanwhile takes its place.
    nonisolated static func w25ReplacingMovedText(_ moved: String, with typed: String, in text: String) -> String {
        guard !moved.isEmpty, text.hasSuffix(moved) else {
            return AgentComposerDraftRestorationReducer.compose(restoredText: text, above: typed)
        }
        return String(text.dropLast(moved.count)) + typed
    }

    /// No editor wrote this text, so a message that came back during the move stays unseen, and in the text once.
    nonisolated func w25ReplaceMovedText(_ moved: String, with typed: String, tabID: UUID) {
        let current = w25CachedDraftState(for: tabID).snapshot
        let draft = AgentSessionDraftRuntime.DraftSnapshotPayload(
            text: Self.w25ReplacingMovedText(moved, with: typed, in: current.text), restorationSequence: current.restorationSequence
        )
        w25SetOptimisticDraft(draft, for: tabID)
        w25EnqueueDraftOp { host in
            let text = host.scope.drafts.text(for: tabID)
            host.scope.drafts.write(tabID: tabID, text: Self.w25ReplacingMovedText(moved, with: typed, in: text))
            host.w25ClearOptimisticDraft(ifMatching: draft, for: tabID)
            if let session = host.scope.sessions[tabID] { host.w25_refreshSnapshotCache(for: session) }
        }
    }

    /// The editor adds only the parts it has not seen, so this can repeat an event that did arrive.
    /// The reason is shown once, also if the editor has loaded the text by now. For other tabs it is out of date later.
    func w25UnseenReturn(tabID: UUID) -> AgentComposerDraftRestorationEvent? {
        let message = scope.drafts.missedReturnMessages[tabID] ?? ""
        scope.drafts.missedReturnMessages.removeAll()
        let fragments = scope.drafts.ledger.tabs[tabID]?.pendingFragments ?? []
        guard !fragments.isEmpty || !message.isEmpty else { return nil }
        let text = scope.drafts.text(for: tabID)
        return .init(id: UUID(), tabID: tabID, text: text, message: message, strategy: .replaceAlways, operation: .init(
            rejectedDraftText: "", draftTextBeforeRestoration: "", composedDraftText: text, fragments: fragments
        ))
    }

    func w25_adoptDestinationHost(
        movedDrafts: [UUID: String]?,
        of tabIDs: Set<UUID>,
        from outgoing: AgentSessionRuntimeHost,
        owner: AgentModeViewModel.SessionIndexOwner,
        sessionIndexStore: AgentWorkspaceSessionIndexStore,
        inputs: W25HostWorkspaceInputs,
        callbacks: W25HostPresentationCallbacks
    ) async -> W25HostBootstrapSnapshot? {
        // Shutdown can win while the presenter drains the outgoing editor.
        guard !scope.isRetiring, !scope.hasReleasedWriterClaims else { return nil }
        w25Aux.hasExplicitWorkspaceInputsUpdate = true
        w25Aux.workspaceInputs = inputs
        w25Aux.presentationCallbacks = callbacks
        w25_installLockBackedPersistenceSaverIfNeeded()
        if let movedDrafts { w25MoveDrafts(movedDrafts, of: tabIDs, from: outgoing) }
        scope.retainExecutableHost()
        for session in scope.sessions.values {
            w25_installRestorationRecoveryObserverSync(on: session)
        }
        workspaceActivation?.recordLifecycleProjectionOwner(sessionIndexStore, owner: owner)
        return w25_makeBootstrapSnapshot()
    }

    func w25_preflightComposeTabsRemoval(
        tabIDs: [UUID],
        workspaceID: UUID,
        hasExactProof: Bool,
        operationIsCurrent: (@Sendable () async -> Bool)?
    ) async -> PromptViewModel.ComposeTabRemovalDecision {
        func claim(for tabID: UUID) -> W25RemovalPreflightClaim {
            guard let session = scope.sessions[tabID] else {
                return W25RemovalPreflightClaim(
                    tabID: tabID, sessionIdentity: nil, activeAgentSessionID: nil,
                    binding: nil, bindingTransitionGeneration: 0, sourceItemsRevision: 0,
                    persistenceMutationGeneration: 0, saveRequestGeneration: 0
                )
            }
            return W25RemovalPreflightClaim(
                tabID: tabID,
                sessionIdentity: ObjectIdentifier(session),
                activeAgentSessionID: session.activeAgentSessionID,
                binding: session.persistentSessionBindingIdentity,
                bindingTransitionGeneration: session.bindingTransitionGeneration,
                sourceItemsRevision: session.sourceItemsRevision,
                persistenceMutationGeneration: session.persistenceMutationGeneration,
                saveRequestGeneration: session.saveRequestGeneration
            )
        }

        if let operationIsCurrent, await !operationIsCurrent() {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "A target binding changed before required persistence."
            ))
        }
        let expectedClaims: [UUID: W25RemovalPreflightClaim]? = hasExactProof
            ? Dictionary(uniqueKeysWithValues: tabIDs.map { ($0, claim(for: $0)) })
            : nil
        var flushedClaims: [W25RemovalPreflightClaim] = []
        var noSaveRequiredTabIDs: Set<UUID> = []

        for tabID in tabIDs {
            if scope.persistence.canRemoveWithoutRequiredSave(for: tabID, workspaceID: workspaceID) {
                noSaveRequiredTabIDs.insert(tabID)
                flushedClaims.append(claim(for: tabID))
                continue
            }
            let admissionIsCurrent: (() -> Bool)? = expectedClaims?[tabID].map { expected in
                { claim(for: tabID) == expected }
            }
            let exactOperationIsCurrent: (@AgentSessionActor () async -> Bool)? = if hasExactProof {
                { [weak self] in
                    if let operationIsCurrent, await !operationIsCurrent() { return false }
                    return self?.scope.isRetiring == false
                }
            } else {
                nil
            }
            switch await scope.persistence.flushSaveRequired(
                for: tabID,
                workspaceID: workspaceID,
                admissionIsCurrent: admissionIsCurrent,
                operationIsCurrent: exactOperationIsCurrent
            ) {
            case .success:
                if let operationIsCurrent, await !operationIsCurrent() {
                    return .abort(.init(
                        stage: .requiredSessionFlush,
                        tabID: tabID,
                        message: "A target binding changed before required persistence."
                    ))
                }
                // The flush advances its own save generation. It cannot authorize a new
                // writer or content that arrived while the exact removal was suspended.
                let flushed = claim(for: tabID)
                if let expected = expectedClaims?[tabID],
                   expected.sessionIdentity != flushed.sessionIdentity || expected.sourceItemsRevision != flushed.sourceItemsRevision
                   || (expected.binding != nil && (expected.binding != flushed.binding || expected.bindingTransitionGeneration != flushed.bindingTransitionGeneration))
                {
                    return .abort(.init(stage: .requiredSessionFlush, tabID: tabID, message: "The target changed during required persistence."))
                }
                flushedClaims.append(flushed)
            case let .failure(failure):
                return .abort(.init(
                    stage: .requiredSessionFlush,
                    tabID: tabID,
                    message: failure.message
                ))
            }
        }
        guard flushedClaims.allSatisfy({ claim(for: $0.tabID) == $0 }),
              noSaveRequiredTabIDs.allSatisfy({ scope.persistence.canRemoveWithoutRequiredSave(for: $0, workspaceID: workspaceID) })
        else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "A target session changed after required persistence completed."
            ))
        }
        return .proceed
    }

    func w25_prepareExactStashDetachSync(
        bindings: [UUID: UUID?],
        activeWorkspaceIDMatches: Bool,
        approvalStore: ApplyEditsApprovalStore,
        retirementOverride: AgentSessionMCPRuntime.SessionAsyncHandler?,
        workspaceFileContextStore: WorkspaceFileContextStore?,
        consumeReleasePermit: @escaping @Sendable (UUID) -> Bool,
        beforeWorktreeRelease: (@Sendable (UUID) async -> Void)?
    ) -> (
        issues: [PromptViewModel.ComposeTabPostRemovalIssue],
        detachedTabs: Set<UUID>,
        detachedOwners: Set<UUID>,
        settle: @Sendable () async -> Void
    ) {
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        var detachedTabs = Set<UUID>()
        var detachedOwners = Set<UUID>()
        var settlements: [@Sendable () async -> Void] = []
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        for (tabID, boundID) in bindings {
            guard let session = scope.sessions[tabID] else { continue }
            guard activeWorkspaceIDMatches, session.activeAgentSessionID == boundID else {
                issues.append(.init(tabID: tabID, reason: .stash, message: "The original stash runtime binding changed."))
                continue
            }
            let settleControl: (@Sendable () async -> Bool)?
            if let context = session.mcpControlContext {
                guard let settle = scope.mcp.detachControlContext(
                    session: session,
                    expectedContext: context,
                    approvalStore: approvalStore,
                    cleanupRegistration: true,
                    requireInactive: true,
                    publishChanges: false
                ) else {
                    issues.append(.init(tabID: tabID, reason: .stash, message: "The original MCP control context could not be detached."))
                    continue
                }
                settleControl = { await settle() }
            } else {
                settleControl = nil
            }
            session.persistedLoadTask?.cancel()
            session.persistedLoadTask = nil
            session.cancelEphemeralRuntimeState()
            let approvalCleanup = interactions.beginApprovalSyncTeardown(for: session, cleanupScope: true)
            let retire = detachProviderResourcesForRetirement(session, retirementOverride: retirementOverride)
            scope.removeSession(tabID: tabID)
            detachedTabs.insert(tabID)
            if let boundID { detachedOwners.insert(boundID) }
            settlements.append {
                await approvalCleanup.value
                _ = await settleControl?()
                await retire()
                if let boundID, let workspaceFileContextStore {
                    await beforeWorktreeRelease?(boundID)
                    await workspaceFileContextStore.releaseSessionWorktreeOwnership(ownerID: boundID) { @Sendable in
                        consumeReleasePermit(boundID)
                    }
                }
            }
        }
        w25_notifySessionsChanged()
        let finalSettlements = settlements
        let settle: @Sendable () async -> Void = {
            await withTaskGroup(of: Void.self) { group in
                for item in finalSettlements {
                    group.addTask { await item() }
                }
            }
        }
        return (issues, detachedTabs, detachedOwners, settle)
    }

    func w25_detachAndSettleExactStash(
        bindings: [UUID: UUID?],
        workspaceID: UUID,
        activeWorkspaceIDMatches: Bool,
        approvalStore: ApplyEditsApprovalStore,
        workspaceFileContextStore: WorkspaceFileContextStore?,
        consumeReleasePermit: @escaping @Sendable (UUID) -> Bool,
        beforeWorktreeRelease: (@Sendable (UUID) async -> Void)?
    ) async -> (issues: [PromptViewModel.ComposeTabPostRemovalIssue], detachedTabs: Set<UUID>) {
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        var detachedTabs = Set<UUID>()
        var settlements: [@Sendable () async -> Void] = []
        let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
        for (tabID, boundID) in bindings {
            guard let session = scope.sessions[tabID] else { continue }
            guard activeWorkspaceIDMatches, session.activeAgentSessionID == boundID else {
                issues.append(.init(tabID: tabID, reason: .stash, message: "The original stash runtime binding changed."))
                continue
            }
            let settleControl: (@Sendable () async -> Bool)?
            if let context = session.mcpControlContext {
                guard let settle = scope.mcp.detachControlContext(
                    session: session,
                    expectedContext: context,
                    approvalStore: approvalStore,
                    cleanupRegistration: true,
                    requireInactive: true,
                    publishChanges: false
                ) else {
                    issues.append(.init(tabID: tabID, reason: .stash, message: "The original MCP control context could not be detached."))
                    continue
                }
                settleControl = { await settle() }
            } else {
                settleControl = nil
            }
            session.persistedLoadTask?.cancel()
            session.persistedLoadTask = nil
            session.cancelEphemeralRuntimeState()
            let approvalCleanup = interactions.beginApprovalSyncTeardown(for: session, cleanupScope: true)
            let retire = detachProviderResourcesForRetirement(session, retirementOverride: nil)
            scope.removeSession(tabID: tabID)
            detachedTabs.insert(tabID)
            settlements.append {
                await approvalCleanup.value
                _ = await settleControl?()
                await retire()
                if let boundID, let workspaceFileContextStore {
                    await beforeWorktreeRelease?(boundID)
                    await workspaceFileContextStore.releaseSessionWorktreeOwnership(ownerID: boundID) { @Sendable in
                        consumeReleasePermit(boundID)
                    }
                }
            }
        }
        w25_notifySessionsChanged()
        for settle in settlements {
            await settle()
        }
        return (issues, detachedTabs)
    }

    func w25_cleanupRemovedComposeTab(
        tabID: UUID,
        boundSessionID: UUID?,
        reason: PromptViewModel.ComposeTabRemovalReason,
        approvalStore: ApplyEditsApprovalStore,
        teardownObserver: (@Sendable (UUID) async -> Void)?,
        releaseWorktreeOwnership: @escaping @Sendable (UUID?) async -> Void
    ) async -> Bool {
        let captured = scope.sessions[tabID]
        if let captured {
            scope.removeSession(tabID: tabID)
            _ = w25_notifySessionChanged(tabID: tabID)
        }
        await teardownObserver?(tabID)
        if let session = captured {
            if scope.sessions[tabID] == nil, reason == .stash {
                session.takeDirectFollowUps()
                session.pendingInstructions.removeAll { $0.queuedTurn != nil }
            }
            session.persistedLoadTask?.cancel()
            session.persistedLoadTask = nil
            session.cancelEphemeralRuntimeState()
            let interactions = scope.interactions(routeID: routeID, approvalStore: approvalStore)
            interactions.cancelPendingQuestion(for: session)
            interactions.cancelPendingApproval(for: session)
            interactions.cancelPendingApplyEditsReview(for: session, reason: "Cancelled because tab is closing")
            await interactions.teardownApprovalSync(for: session, cleanupScope: true)
            AgentSessionInteractionRuntime.cancelPendingInstruction(for: session)
            codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was torn down."
            )
            let mcpContext = AgentSessionComposerSubmitRuntime.detachMCPControlState(for: session) {}
            if let mcpContext {
                await scope.mcp.deactivateControlContext(
                    session: session,
                    expectedContext: mcpContext,
                    approvalStore: approvalStore,
                    cleanupRegistration: true,
                    publishChanges: true
                )
            }
            if session.runState.isActive {
                await scope.execution?.cancelRun(tabID: tabID, session: session)
            }
            await session.teardownACPControllerIfPresent()
            await codexCoordinator.shutdownCodexSession(session)
            await claudeCoordinator.shutdownClaudeSession(session)
        }
        let stillAbsent = scope.sessions[tabID] == nil
        if stillAbsent {
            let resolvedID = boundSessionID ?? captured?.activeAgentSessionID
            await releaseWorktreeOwnership(resolvedID)
            if reason != .stash {
                scope.drafts.pendingTabDrafts.removeValue(forKey: tabID)
                scope.drafts.ledger.remove(tabID: tabID)
            }
        }
        return stillAbsent
    }

    func w25_flushSave(tabID: UUID) async {
        await scope.persistence.flushSave(for: tabID)
    }

    // MARK: - Unavailable Tab Removal

    func w25_inspectSidebarDeleteResident(
        tabID: UUID,
        sessionID: UUID,
        hasNotStartedRecord: Bool,
        hasProducer: Bool
    ) async -> W25SidebarDeleteResidentStatus {
        guard let resident = scope.sessions[tabID] else { return .absent }
        guard resident.activeAgentSessionID == sessionID else {
            return .refused("The requested chat changed before removal.")
        }
        if resident.qualifiedRestorationReadiness.isAuthoritative {
            return .ordinary
        }
        if resident.qualifiedRestorationReadiness.terminalFailure == .missingPayload {
            return .missing
        }
        guard hasNotStartedRecord, resident.persistedLoadTask == nil, !hasProducer else {
            return .refused(
                resident.operationAdmissionFailureMessage
                    ?? "This session could not be restored. Retry loading it or create a new session; its saved data has not been replaced."
            )
        }
        return .needsDiskCheck
    }

    func w25_classifyLoadedSidebarDeleteSession(
        tabID: UUID,
        sessionID: UUID
    ) async -> W25SidebarDeleteLoadedStatus {
        guard let loaded = scope.sessions[tabID],
              loaded.activeAgentSessionID == sessionID
        else {
            return .refused("The requested chat changed before removal.")
        }
        if loaded.qualifiedRestorationReadiness.terminalFailure == .missingPayload {
            return .missing
        }
        if loaded.qualifiedRestorationReadiness.isAuthoritative {
            return .ordinary
        }
        return .refused(
            loaded.operationAdmissionFailureMessage
                ?? "This session could not be restored. Retry loading it or create a new session; its saved data has not been replaced."
        )
    }

    func w25_verifyUnavailableTabRuntime(
        tabID: UUID,
        workspace: WorkspaceModel,
        document: URL?,
        attempt: AgentPersistedLoadAttempt,
        origin: AgentMissingPayloadOrigin,
        hasRecordMatchingAttempt: Bool,
        hasProducer: Bool
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              session.qualifiedRestorationReadiness == .terminal(origin.writer.restoration, .missingPayload),
              hasRecordMatchingAttempt,
              session.sourceItemsRevision == attempt.sourceItemsRevision,
              case let .unique(writer) = scope.resolveWriter(
                  workspaceID: workspace.id,
                  sessionID: origin.writer.sessionID
              ),
              writer.scope === scope, writer.session === session, writer.identity == origin.writer,
              let document,
              AgentMissingPayloadOrigin(writer: writer.identity, workspace: workspace, document: document) == origin,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: origin.writer.sessionID),
              !session.bindingTransitionInProgress, !session.isAwaitingWorkspaceAdoption,
              !session.blocksOwnedSubagentCleanup, !session.isInstallingHandoffWorktreeBindings,
              session.mcpControlContext == nil, session.runID == nil, !session.runState.isActive,
              session.worktreeBindings.isEmpty,
              let binding = session.persistentSessionBindingIdentity,
              !OracleBackgroundInvocationRegistry.shared.hasLiveOwner(.init(workspaceID: workspace.id, binding: binding)),
              !session.isDirty, session.items.isEmpty, session.transcript.turns.isEmpty,
              session.draftText.isEmpty, scope.drafts.pendingTabDrafts[tabID]?.isEmpty != false,
              scope.drafts.ledger.tabs[tabID]?.pendingFragments.isEmpty != false,
              session.pendingFileAttachments.isEmpty, session.pendingTaggedFileAttachments.isEmpty,
              session.attachmentsPendingProviderConsumptionCleanup.isEmpty, session.attachmentTurnState == .idle,
              session.saveDebounceTask == nil, session.saveDebounceRequestID == nil,
              !scope.saveQueue.hasPendingSave(sessionID: origin.writer.sessionID),
              session.persistedLoadTask == nil, !hasProducer
        else { return false }
        return true
    }

    func w25_membershipIdentity(forTabID tabID: UUID) async -> AgentSessionRuntimeStore.MembershipIdentity? {
        guard let session = scope.sessions[tabID] else { return nil }
        return scope.membership(of: session)?.identity
    }

    func w25_detachUnavailableSession(
        tabID: UUID,
        membership: AgentSessionRuntimeStore.MembershipIdentity,
        expectedRestoration: AgentSessionRestorationBindingToken,
        archiving: Bool,
        workspaceID: UUID
    ) async -> Bool {
        guard let session = scope.sessions[tabID] else { return true }
        guard scope.holds(membership, for: session),
              session.currentRestorationBindingToken == expectedRestoration
        else { return false }
        scope.removeSession(tabID: tabID)
        guard scope.sessions[tabID] !== session else { return false }
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
        session.cancelEphemeralRuntimeState()
        if scope.sessions[tabID] == nil {
            scope.drafts.pendingTabDrafts.removeValue(forKey: tabID)
            scope.drafts.ledger.remove(tabID: tabID)
            if !archiving {
                AgentUnsentTextStore.shared.discard(tabID, in: workspaceID)
            }
        }
        _ = w25_notifySessionChanged(tabID: tabID)
        return scope.sessions[tabID] !== session
    }

    // MARK: - Computer Use Arming

    func w25_toggleComputerUse(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier
    ) async -> W25ComputerUseToggleResult {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity,
              session.selectedAgent == .codexExec,
              session.parentSessionID == nil,
              !session.bindingTransitionInProgress
        else { return .init(action: .ignored) }
        if session.isCodexComputerUseArmed {
            await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
            w25_refreshSnapshotCache(for: session)
            return .init(action: .revoked)
        }
        return .init(action: .needsArming)
    }

    func w25_appendErrorToSessionIfCurrent(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        message: String
    ) async {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return }
        session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
    }

    func w25_prepareComputerUseArming(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment?
    ) async -> W25ComputerUseArmingPrepResult {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity,
              session.selectedAgent == .codexExec,
              session.parentSessionID == nil,
              !session.bindingTransitionInProgress
        else {
            return .init(outcome: .ineligible(CodexComputerUseWorkflow.ineligibleMessage))
        }
        if session.isCodexComputerUseArmed {
            return .init(outcome: .alreadyArmed)
        }
        guard session.codexComputerUseArmingRequestID == nil, !session.runState.isActive else {
            return .init(outcome: .busy("Wait for the current Codex operation to finish before enabling Computer Use."))
        }
        guard let expectedAttachment,
              scope.presentation.admissionAttachment(for: session) == expectedAttachment
        else {
            return .init(outcome: .ineligible(CodexComputerUseWorkflow.ineligibleMessage))
        }
        let requestID = UUID()
        let binding = session.persistentSessionBindingIdentity
        let generation = session.bindingTransitionGeneration
        let bindingToken = session.currentRestorationBindingToken
        session.codexComputerUseArmingRequestID = requestID
        w25_refreshSnapshotCache(for: session)
        let runtimeMessage = await codexCoordinator.computerUseRuntimeRequirementMessage()
        let isEnabled = CodexComputerUseWorkflow.isEnabled
        return .init(outcome: .ready(
            requestID: requestID,
            binding: binding,
            transitionGeneration: generation,
            bindingToken: bindingToken,
            runtimeRequirementMessage: runtimeMessage,
            isComputerUseSettingEnabled: isEnabled
        ))
    }

    func w25_verifyComputerUseArmingOrigin(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment,
        requestID: UUID,
        expectedBinding: AgentPersistentSessionBindingIdentity?,
        expectedGeneration: UInt64,
        isAwaitingWorkspaceAdoption: Bool
    ) async -> (isCurrent: Bool, operationAdmissionFailureMessage: String?) {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity,
              session.selectedAgent == .codexExec,
              session.parentSessionID == nil,
              !session.bindingTransitionInProgress,
              scope.presentation.admissionAttachment(for: session) == expectedAttachment,
              !scope.isRetiring,
              workspaceActivation == nil || !isAwaitingWorkspaceAdoption,
              session.codexComputerUseArmingRequestID == requestID,
              session.persistentSessionBindingIdentity == expectedBinding,
              session.bindingTransitionGeneration == expectedGeneration
        else { return (false, nil) }
        return (true, session.operationAdmissionFailureMessage)
    }

    func w25_armCodexComputerUse(
        tabID: UUID,
        expectedSessionIdentity: ObjectIdentifier,
        expectedAttachment: AgentSessionPresentationRuntime.Attachment,
        requestID: UUID,
        armedBindingToken: AgentSessionRestorationBindingToken?,
        isAwaitingWorkspaceAdoption: Bool,
        presenterStillCurrent: @escaping @Sendable () async -> Bool
    ) async -> String? {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionIdentity
        else { return CodexComputerUseWorkflow.ineligibleMessage }
        func sessionStillCurrent() -> Bool {
            !Task.isCancelled
                && !scope.isRetiring
                && (workspaceActivation == nil || !isAwaitingWorkspaceAdoption)
                && scope.sessions[tabID] === session
                && session.selectedAgent == .codexExec
                && session.parentSessionID == nil
                && !session.bindingTransitionInProgress
                && scope.presentation.admissionAttachment(for: session) == expectedAttachment
                && session.codexComputerUseArmingRequestID == requestID
                && session.currentRestorationBindingToken == armedBindingToken
                && session.operationAdmissionFailureMessage == nil
        }
        func canCommitActivation() async -> Bool {
            guard sessionStillCurrent() else { return false }
            guard await presenterStillCurrent() else { return false }
            return sessionStillCurrent()
        }
        guard await canCommitActivation() else {
            return CodexComputerUseWorkflow.ineligibleMessage
        }
        do {
            try await codexCoordinator.armCodexComputerUse(
                session: session,
                requestID: requestID,
                requestIsCurrent: canCommitActivation
            )
            w25_refreshSnapshotCache(for: session)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func w25_clearComputerUseArmingRequest(tabID: UUID, requestID: UUID) async {
        guard let session = scope.sessions[tabID],
              session.codexComputerUseArmingRequestID == requestID
        else { return }
        session.codexComputerUseArmingRequestID = nil
        w25_refreshSnapshotCache(for: session)
    }

    /// Runtime-actor delegate for `AgentModeWorkspaceSwitchCleanupProvider`, keeping discarded-session
    /// MCP teardown off the main actor.
    final class W25WorkspaceSwitchCleanupDelegate: WorkspaceSwitchSessionProviderDelegate {
        private weak var host: AgentSessionRuntimeHost?
        private let approvalStore: ApplyEditsApprovalStore

        init(host: AgentSessionRuntimeHost, approvalStore: ApplyEditsApprovalStore) {
            self.host = host
            self.approvalStore = approvalStore
        }

        func teardownMCPControlForDiscardedSession(
            _ session: AgentTabSession,
            cleanupSessionStore: Bool,
            publishChanges _: Bool,
            deactivateLiveControlContext: Bool
        ) async {
            guard let host else { return }
            host.codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was torn down."
            )
            let context = AgentSessionComposerSubmitRuntime.detachMCPControlState(for: session) {}
            if let context {
                if deactivateLiveControlContext {
                    await host.scope.mcp.deactivateControlContext(
                        session: session,
                        expectedContext: context,
                        approvalStore: approvalStore,
                        cleanupRegistration: cleanupSessionStore,
                        publishChanges: true
                    )
                } else if cleanupSessionStore {
                    await AgentRunSessionStore.cleanup(registration: context.registration)
                }
            }
        }

        func cleanupMCPRunRoutingForDiscardedSession(
            boundSessionID _: UUID?,
            liveSession _: AgentTabSession,
            explicitRunID _: UUID?,
            reason _: String
        ) async {
            // All routes are independent; originating controllers and bootstrap rollback own cleanup receipts.
        }
    }
}
