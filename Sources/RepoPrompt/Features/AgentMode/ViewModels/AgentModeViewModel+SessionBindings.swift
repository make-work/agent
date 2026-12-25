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
import SwiftUI

@MainActor
extension AgentModeViewModel {
    // MARK: - Tab Management

    func onTabChanged(_ tabID: UUID?, allowDuringWorkspaceSwitch: Bool = false) {
        // An actual duplicate of the complete target with live work joins it; it never advances the
        // generation and abandons that work's continuation (§4.5).
        if let tabID, isDuplicateActivationOfLiveTarget(tabID) {
            return
        }
        ui.sharedSession.detach()
        let activationGeneration = advanceSessionActivationGeneration()
        noteSidebarRestoreSelection(tabID)
        let shouldDeferForWorkspaceSwitch = !allowDuringWorkspaceSwitch && workspaceManager?.isSwitchingWorkspace == true
        // Opening a session is the canonical "I've seen it" interaction —
        // clear any unseen-run-state badge the sidebar had queued for it.
        // Runs for every tab activation path (click, keyboard shortcut,
        // programmatic switch, deep link), not just sidebar row selection.
        if let tabID {
            acknowledgeSidebarRunAttention(tabID: tabID)
        }
        w25_pushWorkspaceInputs()

        guard let tabID else {
            if workspaceSwitchInFlight || shouldDeferForWorkspaceSwitch {
                pendingTabIDForLoad = nil
                publishLoadingTranscriptPresentation(tabID: nil)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: nil) }
                return
            }
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        if refusedWorkspaceActivationOwner != nil {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = nil
            if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
            return
        }
        if shouldDeferForWorkspaceSwitch || (canonicalWorkspaceHostPreparation != nil && isAwaitingWorkspaceAdoption) {
            pendingTabIDForLoad = tabID
            activeSessionLoadInProgressTabID = tabID
            publishLoadingTranscriptPresentation(tabID: tabID)
            if !isActiveUISyncSuppressed, isAgentModeActive || isAwaitingWorkspaceAdoption || workspaceSwitchInFlight {
                syncComposerUIState(tabID: tabID)
            }
            return
        }

        if presentSharedSessionIfNeeded(tabID: tabID) || presentUnavailableSessionIfNeeded(tabID: tabID) {
            workspaceSwitchInFlight = false
            pendingTabIDForLoad = nil
            clearBindings()
            return
        }
        guard isAgentModeActive || loadsOpenChatBeforeFirstShow else {
            // Only a committed canonical host has settled independently of the
            // UI. The legacy path still needs activation before a passive editor
            // refresh may allocate a session in the selected tab.
            if allowDuringWorkspaceSwitch, w25_hasCanonicalWorkspaceActivation, !isAwaitingWorkspaceAdoption {
                workspaceSwitchInFlight = false
                activeSessionLoadInProgressTabID = nil
            }
            pendingTabIDForLoad = tabID
            return
        }
        // Otherwise the first show would go back to this tab after a later switch.
        pendingTabIDForLoad = nil

        let hasUnshownDraft = w25_tabSessionSnapshotsByTabID[tabID]?.hasUnshownDraftText == true
            || (workspaceManager?.activeWorkspaceID.map { AgentUnsentTextStore.shared.hasRecordedInput(for: tabID, in: $0) } ?? false)
        guard let session = session(for: tabID, createIfNeeded: hasUnshownDraft) else {
            if workspaceSwitchInFlight,
               !allowDuringWorkspaceSwitch,
               workspaceManager?.composeTab(with: tabID) == nil
            {
                activeSessionLoadInProgressTabID = tabID
                publishLoadingTranscriptPresentation(tabID: tabID)
                if !isActiveUISyncSuppressed { syncComposerUIState(tabID: tabID) }
                return
            }
            workspaceSwitchInFlight = false
            // No bound agent session for this tab yet.
            activeSessionLoadInProgressTabID = nil
            clearBindings()
            return
        }

        let isAlreadyLoaded = w25_tabSessionSnapshotsByTabID[tabID]?.hasLoadedPersistedState == true
            || (w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: tabID)?.hasLoadedPersistedState } == true)
        guard !isAlreadyLoaded else {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            attachSelectedHostWriterIfNeeded(session)
            ui.sharedSession.restoreDraftIfNeeded(session, in: self)
            applySessionToBindings(session)
            return
        }

        // Newer local content left by a cancelled load owns the scope: re-present it and never
        // automatically retry disk over it (§4.3/§4.5).
        if retainsCancelledLocalDrift(session) {
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            publishRetainedLocalProjection(session)
            return
        }

        activeSessionLoadInProgressTabID = tabID
        publishLoadingTranscriptPresentation(tabID: tabID)
        applySessionToBindings(session)
        liveActivationContinuation = (tabID, activationGeneration)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if liveActivationContinuation?.tabID == tabID,
                   liveActivationContinuation?.generation == activationGeneration
                {
                    liveActivationContinuation = nil
                }
            }
            #if DEBUG
                defer { test_afterTabActivationContinuation?(tabID, activationGeneration) }
            #endif
            await loadSessionFromDisk(for: session)
            guard sessionActivationGeneration == activationGeneration else { return }
            guard currentTabID == tabID else { return }
            guard sessions[tabID] === session else { return }
            workspaceSwitchInFlight = false
            // A cancelled load whose newer local content owns the scope keeps that projection instead
            // of the strict loading frame (§4.3).
            if retainsCancelledLocalDrift(session) {
                activeSessionLoadInProgressTabID = nil
                publishRetainedLocalProjection(session)
                return
            }
            attachSelectedHostWriterIfNeeded(session)
            ui.sharedSession.restoreDraftIfNeeded(session, in: self)
            applySessionToBindings(session)
            activeSessionLoadInProgressTabID = nil
            let reconnect = await runtimeHost.w25_reconnectActiveNativeSessionIfNeeded(tabID: tabID)
            if reconnect.needsCodexReconnect {
                await runtimeHost.w25_ensureCodexNativeSession(tabID: tabID)
            }
            if reconnect.needsClaudeReconnect {
                await reconnectClaudeNativeSessionIfNeeded(session)
            }
        }
    }

    /// Prepares a stashed/archived tab for interactive restore: opens the live transcript if it is
    /// actively running in another host (preserving active-run safety), or retires an idle retained
    /// oversight host before unstashing so the tab lands directly in its live interactive view.
    func prepareStashedTabForRestore(tabID: UUID, sessionID: UUID?, workspaceID: UUID) async -> Bool {
        guard let workspace = workspaceManager?.activeWorkspace, workspace.id == workspaceID else { return false }
        if presentRunningSessionTranscript(tabID: tabID, expectedSessionID: sessionID, in: workspace) {
            return false
        }
        if let sessionID,
           let owners = preparedSessionRuntimes,
           await runtimeHost.w25_hasPreparedRuntime(owners, sessionID: sessionID)
        {
            guard await runtimeHost.w25_claimPreparedRuntimeVisit(owners, sessionID: sessionID) else { return false }
            let released = await owners.releasePreparedOversightOwnerForVisit(
                sessionID: sessionID,
                preparingReplacement: false
            )
            await runtimeHost.w25_finishPreparedRuntimeVisit(owners, sessionID: sessionID)
            guard released else {
                if let current = workspaceManager?.activeWorkspace, current.id == workspaceID {
                    _ = presentRunningSessionTranscript(tabID: tabID, expectedSessionID: sessionID, in: current)
                }
                return false
            }
        }
        return !Task.isCancelled && workspaceManager?.activeWorkspaceID == workspaceID
    }

    func authoritativeSessionID(for tab: ComposeTabState) -> UUID? {
        w25_tabSessionSnapshotsByTabID[tab.id]?.activeAgentSessionID
            ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: tab.id)?.sessionID }
            ?? tab.activeAgentSessionID
    }

    func explicitActiveSessionID(for tabID: UUID) -> UUID? {
        if let sessionID = w25_tabSessionSnapshotsByTabID[tabID]?.activeAgentSessionID
            ?? w25_runtimeScopeID.flatMap({ sessionDirectory.snapshot.entry(scopeID: $0, tabID: tabID)?.sessionID })
        {
            return sessionID
        }
        if let carrier = workspaceManager?.firstTabCarrier(tabID: tabID, includeStashed: true) {
            return carrier.tab.activeAgentSessionID
        }
        let canUseWorkspaceSnapshot = workspaceSwitchInFlight
            || workspaceManager?.isSwitchingWorkspace == true
            || workspaceManager == nil
        guard canUseWorkspaceSnapshot, lastKnownWorkspaceSnapshot?.consolidatedIntoWorkspaceID == nil else {
            return nil
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.composeTabs.first(where: { $0.id == tabID })?.activeAgentSessionID {
            return tabSessionID
        }
        if let tabSessionID = lastKnownWorkspaceSnapshot?.stashedTabs.first(where: { $0.tab.id == tabID })?.tab.activeAgentSessionID {
            return tabSessionID
        }
        return nil
    }

    func composerSourceAgentSessionID(tabID: UUID, session: TabSession?) -> UUID? {
        let resolvedTabID = w25_tabID(for: session) ?? tabID
        return w25_tabSessionSnapshotsByTabID[resolvedTabID]?.activeAgentSessionID
            ?? explicitActiveSessionID(for: tabID)
    }

    private func preferredSidebarSessionID(for tabID: UUID) -> UUID? {
        if let workspaceManager,
           let workspaceID = workspaceManager.activeWorkspaceID,
           let tab = workspaceManager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)
        {
            return preferredActiveSidebarEntry(for: tabID, tabName: tab.name, workspaceID: workspaceID)?.id
        }
        return AgentModeSidebarSessionBuilder.preferredSidebarEntry(for: tabID, tabName: nil, entries: sessionIndexStore.ownerValidatedEntries(forTabID: tabID))?.id
    }

    func boundSessionID(for tabID: UUID) -> UUID? {
        explicitActiveSessionID(for: tabID) ?? preferredSidebarSessionID(for: tabID)
    }

    func agentWorkspaceLookupContextIdentity(tabID: UUID?, session: TabSession? = nil) -> AgentWorkspaceLookupContextIdentity {
        guard let tabID else {
            return AgentWorkspaceLookupContextSource(activeAgentSessionID: nil, worktreeBindings: []).identity
        }
        let resolvedTabID = w25_tabID(for: session) ?? tabID
        return AgentWorkspaceLookupContextSource(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: session),
            worktreeBindings: w25_tabSessionSnapshotsByTabID[resolvedTabID]?.worktreeBindings ?? []
        ).identity
    }

    func activeAgentWorkspaceLookupContext() async -> WorkspaceLookupContext {
        guard let tabID = currentTabID else { return .visibleWorkspace }
        return await agentWorkspaceLookupContext(tabID: tabID, session: sessions[tabID])
    }

    func agentWorkspaceLookupContext(tabID: UUID, session: TabSession? = nil) async -> WorkspaceLookupContext {
        guard let source = providerWorkspaceSource(tabID: tabID, session: session) else { return .visibleWorkspace }
        return await source.lookupContext()
    }

    func providerWorkspaceSource(tabID: UUID?, session: TabSession?) -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard let store = promptManager?.workspaceFileContextStore else { return nil }
        guard let tabID else { return .init(store: store, lookupSource: nil) }
        let resolvedTabID = w25_tabID(for: session) ?? tabID
        let snapshot = w25_tabSessionSnapshotsByTabID[resolvedTabID]
        let source: AgentWorkspaceLookupContextSource? = snapshot?.isWorktreeBindingTransitionInProgress == true ? nil : .init(
            activeAgentSessionID: composerSourceAgentSessionID(tabID: tabID, session: session),
            worktreeBindings: snapshot?.worktreeBindings ?? []
        )
        return .init(store: store, lookupSource: source)
    }

    func makeSession(for tabID: UUID) -> TabSession {
        _ = persistenceRuntime
        _ = mcpRuntime
        #if DEBUG
            // Tests without a prompt manager rebuild at once. The host outlives this window.
            runtimeSessionStore.observation.coalescesDerivedRefresh = { [weak self] in
                guard let self else { return true }
                return promptManager != nil || test_allowsScheduledDerivedTranscriptRefreshWithoutPromptManager
            }
        #endif
        let newSession = runtimeSessionStore.makeSession(tabID: tabID, perfRecorder: perfRecorder)
        // Initialize new session with current UI selection
        newSession.selectedAgent = selectedAgent
        newSession.selectedModelRaw = selectedModelRaw
        newSession.selectedReasoningEffortRaw = selectedReasoningEffortRaw
        newSession.autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
        if let sessionID = explicitActiveSessionID(for: tabID),
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(newSession, from: indexEntry)
        } else if explicitActiveSessionID(for: tabID) == nil, newSession.selectedAgent.usesClaudeTooling {
            newSession.selectedClaudeEffortRaw = newSession.selectedClaudeEffortRaw ?? providerBindingService.claudeEffortLevel(
                forModelRaw: newSession.selectedModelRaw,
                agentKind: newSession.selectedAgent
            ).rawValue
        }
        if let draft = tabDraftText.removeValue(forKey: tabID) {
            newSession.draftText = draft.text
            newSession.pendingFileAttachments = draft.attachments
            newSession.pendingTaggedFileAttachments = draft.tags
        }
        w25_tabIDBySessionObjectID[ObjectIdentifier(newSession)] = tabID
        return newSession
    }

    func agentMessageRuntimeFooters(for tabID: UUID?) -> [UUID: AgentMessageRuntimeFooter] {
        guard let tabID else { return [:] }
        return w25_tabSessionSnapshotsByTabID[tabID]?.runtimeFooters ?? [:]
    }

    /// Reversal record for `recordAgentTurnUserAnchor`, so an optimistic user
    /// bubble that is later removed before provider dispatch can also roll back
    /// the turn-runtime bookkeeping recorded for it. Every restore is guarded
    /// against interleaved mutations: state is only reverted when it still
    /// matches what `recordAgentTurnUserAnchor` wrote.
    typealias AgentTurnUserAnchorRollbackState = RepoPromptAgentRuntime.AgentTurnUserAnchorRollbackState

    /// Async runtime-actor entry point for recording a turn user anchor.
    func w25_recordAgentTurnUserAnchor(
        tabID: UUID,
        userItem: AgentChatItem
    ) async -> AgentTurnUserAnchorRollbackState? {
        await runtimeHost.w25_recordTurnUserAnchor(tabID: tabID, userItem: userItem)
    }

    /// Legacy sync compatibility overload (W4-REMOVE).
    @discardableResult
    func recordAgentTurnUserAnchor(
        for session: TabSession,
        userItem: AgentChatItem
    ) -> AgentTurnUserAnchorRollbackState {
        runtimeSessionStore.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
    }

    /// Rolls back the turn-runtime bookkeeping recorded for an optimistic user
    /// bubble whose turn was never delivered to the provider. Restores are
    /// conditional so state mutated by other runtime activity in the meantime
    /// is never overwritten.
    func rollbackAgentTurnUserAnchor(
        _ rollback: AgentTurnUserAnchorRollbackState,
        session: TabSession
    ) {
        guard let tabID = w25_tabID(for: session) else { return }
        Task { [runtimeHost] in
            await runtimeHost.w25_rollbackTurnUserAnchor(rollback, tabID: tabID)
        }
    }

    private func w25_lookupSingleClaimWorkspaceID(forTabID targetTabID: UUID) -> UUID? {
        let claims = workspaceManager?.sessionCarriers(sessionIDs: [], tabIDs: [targetTabID]) ?? []
        let owner = claims.first?.workspaceID
        return claims.allSatisfy { $0.workspaceID == owner } ? owner : nil
    }

    private func w25_readWorkspaceSessionID(forTabID targetTabID: UUID, inWorkspaceID workspaceID: UUID) -> UUID? {
        workspaceManager?.activeAgentSessionID(forTabID: targetTabID, inWorkspaceID: workspaceID)
    }

    private func w25_compareAndSetWorkspaceSessionID(
        expected: UUID?,
        replacement: UUID?,
        forTabID targetTabID: UUID,
        inWorkspaceID workspaceID: UUID
    ) -> Bool {
        workspaceManager?.compareAndSetActiveAgentSessionID(
            expected: expected,
            replacement: replacement,
            forTabID: targetTabID,
            inWorkspaceID: workspaceID
        ) == true
    }

    private func w25_resumeQueuedPreparedRuntimeVisit(
        targetTabID: UUID,
        requestedSessionID: UUID,
        workspace: WorkspaceModel,
        expectedVisibleID: UUID?,
        intent: UUID?
    ) {
        guard !hasPreparedForWindowClose,
              sessions[targetTabID] != nil || w25_tabSessionSnapshotsByTabID[targetTabID] != nil,
              workspaceManager?.activeWorkspaceID == workspace.id,
              workspaceManager?.activeAgentSessionID(forTabID: targetTabID) == expectedVisibleID
        else { return }
        Task {
            _ = await self.activateRoutedAgentSession(
                tabID: targetTabID,
                sessionID: requestedSessionID,
                workspace: workspace,
                visitIntent: intent
            )
        }
    }

    func prepareSessionForRunStart(tabID: UUID, session: TabSession) async {
        let explicitSessionID = explicitActiveSessionID(for: tabID)
        let prep = await runtimeHost.w25_prepareSessionForRunStart(
            tabID: tabID,
            explicitSessionID: explicitSessionID,
            lookupSingleClaimWorkspaceID: { [weak self] targetTabID in
                await self?.w25_lookupSingleClaimWorkspaceID(forTabID: targetTabID)
            }
        )
        if let snapshot = await runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
            w25_applyTabSessionSnapshot(snapshot)
        }
        guard prep.activeSessionID != nil else { return }
        if prep.needsDiskLoad {
            await loadSessionFromDisk(for: session)
        }
    }

    func session(for tabID: UUID, createIfNeeded: Bool) -> TabSession? {
        if let existing = sessions[tabID] {
            interactionRuntime.ensureApprovalSync(for: existing)
            return existing
        }
        guard canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption else { return nil }
        let explicitSessionID = explicitActiveSessionID(for: tabID)
        guard createIfNeeded || explicitSessionID != nil else {
            return nil
        }
        // A projection has no local writer slot. Never turn a rejected persistent
        // binding into a new, unbound conversation in the same carrier.
        if let explicitSessionID, canonicalWorkspaceHostPreparation != nil {
            switch runtimeSessionStore.resolveWriter(sessionID: explicitSessionID) {
            case .unavailable(.absent): break
            case .unique, .unavailable, .conflicting: return nil
            }
        }
        let newSession = makeSession(for: tabID)
        if let explicitSessionID {
            _ = installPersistentSessionBinding(
                sessionID: explicitSessionID,
                on: newSession,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: false
            )
        }
        if newSession.activeAgentSessionID == nil {
            let draft = workspaceManager.flatMap { manager in
                manager.activeWorkspaceID.flatMap { workspaceID in
                    manager.composeTab(for: WorkspaceSelectionIdentity(workspaceID: workspaceID, tabID: tabID))
                }
            }
            newSession.initializeUnboundConversation(isForegroundDraft: draft?.isForegroundAgentDraft == true)
        }
        seedSortMetadataForUnhydratedSession(newSession, tabID: tabID)
        installRuntimeSession(newSession)
        if let scope = transcriptPresentationScope(for: newSession) {
            if explicitSessionID != nil { transcriptRestoration.expectSavedBinding(in: scope) }
            if tabID == currentTabID, !isActiveUISyncSuppressed { syncTranscriptUIState() }
        }
        interactionRuntime.ensureApprovalSync(for: newSession)
        return newSession
    }

    private func seedSortMetadataForUnhydratedSession(_ session: TabSession, tabID: UUID) {
        guard session.activeAgentSessionID != nil, !session.hasLoadedPersistedState else { return }
        if let sessionID = session.activeAgentSessionID,
           let indexEntry = ownerValidatedSessionIndex[sessionID]
        {
            seedUnhydratedSession(session, from: indexEntry)
        }
        if let cachedLastUserMessageAt = ownerValidatedSessionListSortDates[tabID] {
            session.lastUserMessageAt = cachedLastUserMessageAt
        }
        if let tabLastModified = promptManager?.currentComposeTabs.first(where: { $0.id == tabID })?.lastModified
            ?? workspaceManager?.composeTab(with: tabID)?.lastModified
        {
            session.lastActivityAt = tabLastModified
        }
    }

    private func seedUnhydratedSession(_ session: TabSession, from indexEntry: AgentSessionIndexEntry) {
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
        // The index cannot opt a replacement binding into standalone provider turns.
        session.oversight.periodicIdleWakeAllowsStandalone = false
        session.oversight.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(indexEntry.periodicIdleWakeIntervalSeconds)
    }

    func beginDraftAttachmentIntake(tabID: UUID) -> AnyCancellable? {
        guard w25_tabSessionSnapshotsByTabID[tabID] != nil || sessions[tabID] != nil else { return nil }
        let token = UUID()
        let host = runtimeHost
        Task {
            await host.w25_beginDraftAttachmentIntakeHold(tabID: tabID, token: token)
        }
        return AnyCancellable {
            Task {
                await host.w25_endDraftAttachmentIntakeHold(token: token)
            }
        }
    }

    func installRestorationRecoveryObserver(on session: TabSession) {
        guard let tabID = w25_tabID(for: session) else { return }
        if let notice = w25_tabSessionSnapshotsByTabID[tabID]?.restorationRecoveryNotice {
            ui.transcript.updateRestorationRecoveryNotice(notice, for: tabID)
        }
        Task { [weak self] in
            guard let self else { return }
            let notice = await runtimeHost.w25_installRestorationRecoveryObserver(tabID: tabID)
            guard sessions[tabID] === session || w25_tabSessionSnapshotsByTabID[tabID] != nil else { return }
            ui.transcript.updateRestorationRecoveryNotice(notice, for: tabID)
        }
    }

    func clearRestorationRecoveryObserver(on session: TabSession) {
        guard let tabID = w25_tabID(for: session) else { return }
        Task { [runtimeHost] in
            await runtimeHost.w25_clearRestorationRecoveryObserver(tabID: tabID)
        }
    }

    func applyTranscriptAutoFollowArmingState(_ state: AgentTranscriptAutoFollowArmingState, to session: TabSession) {
        guard let tabID = w25_tabID(for: session) else { return }
        Task { [weak self] in
            guard let self else { return }
            let changed = await runtimeHost.w25_applyTranscriptAutoFollowArmingState(state, tabID: tabID)
            guard changed, tabID == currentTabID, let live = sessions[tabID] else { return }
            updateBindingsFromSession(live)
        }
    }

    func cancelPersistedLoad(for session: TabSession) {
        guard let tabID = w25_tabID(for: session) else { return }
        Task { [runtimeHost] in
            await runtimeHost.w25_cancelPersistedLoad(tabID: tabID)
        }
    }

    func markSessionAsFreshlyCreated(_ session: TabSession) {
        guard let tabID = w25_tabID(for: session) else { return }
        if let snapshot = w25_tabSessionSnapshotsByTabID[tabID], !snapshot.isCreating {
            return
        }
        cancelPersistedLoad(for: session)
        let isLiveSession = sessions[tabID] === session
        if isLiveSession { transcriptRestoration.invalidateBinding(for: tabID) }
        defer {
            if isLiveSession { syncTranscriptUIState() }
        }
        sessionIndexStore.removeSortDate(forTabID: tabID)
        if currentTabID == tabID {
            activeSessionLoadInProgressTabID = nil
            workspaceSwitchInFlight = false
            setActiveTranscriptBindingsHydrated(true)
        }
        Task { [weak self] in
            guard let self else { return }
            _ = await runtimeHost.w25_markSessionAsFreshlyCreated(tabID: tabID)
            if let snapshot = await runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
                w25_applyTabSessionSnapshot(snapshot)
            }
        }
    }

    func session(for tabID: UUID) -> TabSession {
        // The create-if-needed path only refuses while the canonical presenter lacks authority.
        // Never bypass it by inserting a fallback into the old scope.
        session(for: tabID, createIfNeeded: true) ?? unadmittedSession(tabID: tabID)
    }

    func applyEditsScope(for tabID: UUID) -> ApplyEditsApprovalScope {
        ApplyEditsApprovalScope(windowID: windowID, tabID: tabID)
    }

    func teardownApplyEditsApprovalSessionSync(
        for session: TabSession,
        cleanupScope: Bool
    ) async {
        guard let tabID = w25_tabID(for: session) else { return }
        await runtimeHost.w25_teardownApprovalSync(
            tabID: tabID,
            approvalStore: applyEditsApprovalStore,
            cleanupScope: cleanupScope
        )
    }

    private func handleSidebarRefreshBindingMutation(
        tabID: UUID,
        sessionID: UUID?
    ) {
        // Native row providers capture the UUID from the sidebar's cached row.
        // Publish identity changes even when no index refresh is in flight.
        syncSidebarUIState(refresh: true, reason: .sessionList)
        guard let token = activeSessionIndexRefreshToken,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(tabID)
        else {
            return
        }
        let expectedSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[tabID]
        guard expectedSessionID != sessionID else { return }

        let workspace = currentWorkspaceSnapshot(for: token.owner)
            ?? activeSessionIndexRefreshWorkspace
        cancelSessionIndexRefresh()
        sessionIndexStore.setSessionListCacheReady(false, for: token.owner)
        guard let workspace,
              workspace.id == token.owner.workspaceID,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            // Mismatched owner/workspace abandons the old transaction (§5.5).
            sessionIndexStore.abandonSidebarRestore(owner: token.owner)
            return
        }
        // Same-owner restart is a replacement: the join transfers to the new token.
        refreshSessionListCache(for: workspace, owner: token.owner)
    }

    /// Identity-only preparation of already-loaded state. Never mounts, hydrates, or resumes.
    /// A repaired binding remains pending: menu activity cannot earn restoration authority.
    func prepareSidebarOversightSession(tabID: UUID, sessionID: UUID, workspaceID: UUID) {
        guard !Task.isCancelled, workspaceManager?.activeWorkspaceID == workspaceID,
              agentSessionLinkComposeTabDescriptors().contains(where: {
                  $0.tabID == tabID && $0.sessionID == sessionID && $0.workspaceID == workspaceID
              })
        else { return }
        Task { [weak self] in
            guard let self else { return }
            let prepared = await runtimeHost.w25_prepareSidebarOversightSession(
                tabID: tabID,
                sessionID: sessionID,
                workspaceID: workspaceID,
                windowID: windowID,
                lookupSingleClaimWorkspaceID: { [weak self] targetTabID in
                    await self?.w25_lookupSingleClaimWorkspaceID(forTabID: targetTabID)
                }
            )
            guard prepared else { return }
            if let snapshot = await runtimeHost.w25_tabSessionSnapshot(forTabID: tabID) {
                w25_applyTabSessionSnapshot(snapshot)
            }
            transcriptRestoration.invalidateBinding(for: tabID)
            handleSidebarRefreshBindingMutation(tabID: tabID, sessionID: sessionID)
            rebuildAgentSessionLinkSubagentCensus()
            postAgentSessionBindingDidChange(tabID: tabID, previousSessionID: nil, sessionID: sessionID)
            if currentTabID == tabID, let session = sessions[tabID] {
                publishTranscriptPresentation(from: session)
            }
        }
    }

    /// Async runtime-actor binding installation taking value parameters only.
    @discardableResult
    func w25_installPersistentSessionBinding(
        sessionID: UUID?,
        tabID: UUID,
        mutationTarget: PersistentSessionBindingMutationTarget,
        invalidateAsyncWork: Bool,
        freshCreationWorkspaceID: UUID? = nil
    ) async -> W25BindingInstallResult {
        let compareAndSetWorkspaceID: UUID? = switch mutationTarget {
        case .runtimeOnly: nil
        case let .compareAndSet(workspaceID): workspaceID
        }
        let hasPreparedRuntime: Bool = if let sessionID, let owners = preparedSessionRuntimes {
            await runtimeHost.w25_hasPreparedRuntime(owners, sessionID: sessionID)
        } else {
            false
        }
        if invalidateAsyncWork {
            removePendingUIRefresh(for: tabID)
        }
        let result = await runtimeHost.w25_installPersistentSessionBinding(
            tabID: tabID,
            sessionID: sessionID,
            compareAndSetWorkspaceID: compareAndSetWorkspaceID,
            invalidateAsyncWork: invalidateAsyncWork,
            freshCreationWorkspaceID: freshCreationWorkspaceID,
            approvalStore: applyEditsApprovalStore,
            hasPreparedRuntimeForRequested: hasPreparedRuntime,
            readWorkspaceSessionID: { [weak self] targetTabID, workspaceID in
                await self?.w25_readWorkspaceSessionID(forTabID: targetTabID, inWorkspaceID: workspaceID)
            },
            compareAndSetWorkspaceSessionID: { [weak self] expected, replacement, targetTabID, workspaceID in
                await self?.w25_compareAndSetWorkspaceSessionID(
                    expected: expected,
                    replacement: replacement,
                    forTabID: targetTabID,
                    inWorkspaceID: workspaceID
                ) ?? false
            },
            lookupSingleClaimWorkspaceID: { [weak self] targetTabID in
                await self?.w25_lookupSingleClaimWorkspaceID(forTabID: targetTabID)
            },
            cleanupRetiredClaudeRun: { [weak self] previousSessionID, retiredRunID in
                guard let self else { return }
                await cleanupLegacyMCPRunRoutingIfPresent(
                    boundSessionID: previousSessionID,
                    liveSession: nil,
                    explicitRunID: retiredRunID,
                    reason: "claudeNative.rebind"
                )
            }
        )
        if let snapshot = result.snapshot {
            w25_applyTabSessionSnapshot(snapshot)
        }
        if result.binding != nil || sessionID == nil {
            if sessions[tabID] != nil || w25_tabSessionSnapshotsByTabID[tabID] != nil {
                transcriptRestoration.invalidateBinding(for: tabID)
                if !isActiveUISyncSuppressed {
                    syncTranscriptUIState()
                }
            }
            handleSidebarRefreshBindingMutation(tabID: tabID, sessionID: result.binding?.sessionID ?? sessionID)
            rebuildAgentSessionLinkSubagentCensus()
            postAgentSessionBindingDidChange(
                tabID: tabID,
                previousSessionID: result.previousSessionID,
                sessionID: result.binding?.sessionID ?? sessionID
            )
            if tabID == currentTabID {
                publishLoadingTranscriptPresentation(tabID: tabID)
            }
        }
        return result
    }

    /// Async runtime-actor binding installation inferring workspace from current main-actor state.
    @discardableResult
    func w25_installPersistentSessionBindingUpdatingInferredWorkspace(
        sessionID: UUID?,
        tabID: UUID,
        invalidateAsyncWork: Bool,
        freshCreationWorkspaceID: UUID? = nil
    ) async -> W25BindingInstallResult {
        guard let workspaceManager else {
            return await w25_installPersistentSessionBinding(
                sessionID: sessionID,
                tabID: tabID,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: invalidateAsyncWork,
                freshCreationWorkspaceID: freshCreationWorkspaceID
            )
        }
        let workspaceID: UUID? = if let activeWorkspaceID = workspaceManager.activeWorkspaceID {
            activeWorkspaceID
        } else if let ownerWorkspaceID = sessionIndexOwner?.workspaceID {
            ownerWorkspaceID
        } else if let snapshotWorkspaceID = lastKnownWorkspaceSnapshot?.id {
            snapshotWorkspaceID
        } else {
            workspaceManager.uniqueSessionCarrier(tabID: tabID)?.workspaceID
        }
        guard let workspaceID else {
            return .init(binding: nil, previousSessionID: nil, creationHandle: nil, snapshot: nil)
        }
        return await w25_installPersistentSessionBinding(
            sessionID: sessionID,
            tabID: tabID,
            mutationTarget: .compareAndSet(workspaceID: workspaceID),
            invalidateAsyncWork: invalidateAsyncWork,
            freshCreationWorkspaceID: freshCreationWorkspaceID
        )
    }

    @discardableResult
    func w25_ensureSessionBoundToTab(
        tabID: UUID,
        onCreated: ((AgentSessionCreationHandle) -> Void)? = nil
    ) async -> UUID? {
        if let existing = await runtimeHost.w25_activeSessionID(forTabID: tabID) {
            return existing
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID else { return nil }
        w25_activeUISyncSuppressionDepth += 1
        let result = await w25_installPersistentSessionBindingUpdatingInferredWorkspace(
            sessionID: nil,
            tabID: tabID,
            invalidateAsyncWork: true,
            freshCreationWorkspaceID: workspaceID
        )
        w25_activeUISyncSuppressionDepth -= 1
        syncTranscriptUIState()
        if let handle = result.creationHandle {
            onCreated?(handle)
        }
        return result.binding?.sessionID
    }

    enum PersistentSessionBindingMutationTarget {
        case runtimeOnly
        case compareAndSet(workspaceID: UUID)
    }

    /// Single mutation path for the runtime binding between a compose tab and a
    /// persistent Agent session. Workspace metadata mirrors this identity but is
    /// never used as a generation source.
    @discardableResult
    func installPersistentSessionBinding(
        sessionID: UUID?,
        on session: TabSession,
        mutationTarget: PersistentSessionBindingMutationTarget,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        if let sessionID, !runtimeSessionStore.permitsBinding(sessionID, on: session) { return nil }
        if let sessionID,
           preparedSessionRuntimes?.hasPreparedRuntime(sessionID) == true
        {
            return nil
        }
        if let freshCreation, case let .compareAndSet(workspaceID) = mutationTarget,
           freshCreation.workspaceID != workspaceID { return nil }
        var qualifiesUnscopedBinding = false
        if session.activeAgentSessionID == sessionID {
            guard case let .compareAndSet(workspaceID) = mutationTarget,
                  let binding = session.persistentSessionBindingIdentity
            else {
                return session.persistentSessionBindingIdentity
            }
            if let boundWorkspaceID = binding.workspaceID {
                return boundWorkspaceID == workspaceID ? binding : nil
            }
            // An explicit carrier CAS may qualify an otherwise idle unscoped binding. Rotate
            // its incarnation and rehydrate; neither UI selection nor old readiness earns the
            // new workspace's payload authority. Never disturb admitted work or an in-flight save.
            guard !session.bindingTransitionInProgress, !session.isDirty,
                  !session.qualifiedRestorationReadiness.isCreating,
                  !bindingHasSynchronousOwnership(session),
                  !saveInFlightSessionIDs.contains(binding.sessionID),
                  workspaceManager?.activeAgentSessionID(forTabID: session.tabID, inWorkspaceID: workspaceID) == binding.sessionID
            else { return nil }
            qualifiesUnscopedBinding = true
        }

        if let owner = session.oracleBackgroundOwner {
            runtimeSessionStore.interactions(routeID: runtimeHost.route.identity.routeID, approvalStore: applyEditsApprovalStore).closeOracleBackground(for: session)
            guard OracleBackgroundInvocationRegistry.shared.isDrained(owner) else { return nil }
            session.oracleBackgroundOwner = nil
            session.oracleBackgroundDrain = nil
            session.oracleBackgroundAwareness.resetContext()
        }
        let previousSessionID = session.activeAgentSessionID
        let previousBinding = session.persistentSessionBindingIdentity
        var deferredCreationWorkspaceID: UUID?
        switch mutationTarget {
        case .runtimeOnly:
            break
        case let .compareAndSet(workspaceID):
            guard let workspaceManager else { return nil }
            let currentWorkspaceSessionID = workspaceManager.activeAgentSessionID(
                forTabID: session.tabID,
                inWorkspaceID: workspaceID
            )
            guard currentWorkspaceSessionID == previousSessionID else {
                #if DEBUG
                    perfRecorder.event(
                        "agentSessionBinding.workspaceConflict",
                        tabID: session.tabID,
                        fields: [
                            "expectedSessionID": previousSessionID?.uuidString ?? "nil",
                            "currentSessionID": currentWorkspaceSessionID?.uuidString ?? "nil",
                            "requestedSessionID": sessionID?.uuidString ?? "nil"
                        ]
                    )
                #endif
                return nil
            }
            if freshCreation != nil {
                guard previousSessionID == nil else { return nil }
                deferredCreationWorkspaceID = workspaceID
            } else {
                guard workspaceManager.compareAndSetActiveAgentSessionID(
                    expected: previousSessionID,
                    replacement: sessionID,
                    forTabID: session.tabID,
                    inWorkspaceID: workspaceID
                ) else {
                    return nil
                }
            }
        }

        if session.claudeController != nil {
            let retiredRunID = session.runID
            claudeCoordinator.prepareForConversationResetSync(session)
            if let retiredRunID {
                Task { await self.cleanupLegacyMCPRunRoutingIfPresent(boundSessionID: previousSessionID, liveSession: nil, explicitRunID: retiredRunID, reason: "claudeNative.rebind") }
            }
        }
        if invalidateAsyncWork {
            cancelPersistedLoad(for: session)
            removePendingUIRefresh(for: session.tabID)
        }
        _ = session.beginPersistentBindingTransition()
        let bindingWorkspaceID: UUID?
        switch mutationTarget {
        case let .compareAndSet(workspaceID):
            bindingWorkspaceID = workspaceID
        case .runtimeOnly:
            // Multiple physical claims can identify one workspace. Keep them all for
            // mutation admission, which must still refuse an ambiguous tab.
            if let freshCreation {
                bindingWorkspaceID = freshCreation.workspaceID
            } else {
                let claims = workspaceManager?.sessionCarriers(sessionIDs: [], tabIDs: [session.tabID]) ?? []
                let owner = claims.first?.workspaceID
                bindingWorkspaceID = claims.allSatisfy { $0.workspaceID == owner } ? owner : nil
            }
        }
        let binding = sessionID.map {
            AgentPersistentSessionBindingIdentity(tabID: session.tabID, sessionID: $0, workspaceID: bindingWorkspaceID)
        }
        session.installPersistentSessionBinding(binding)
        if qualifiesUnscopedBinding { session.hasLoadedPersistedState = false }
        if let freshCreation {
            _ = session.acceptFreshCreation(freshCreation, workspaceID: freshCreation.workspaceID)
        }
        if let workspaceID = deferredCreationWorkspaceID {
            guard freshCreation?.creationHandle != nil,
                  workspaceManager?.compareAndSetActiveAgentSessionID(
                      expected: previousSessionID, replacement: sessionID,
                      forTabID: session.tabID, inWorkspaceID: workspaceID
                  ) == true
            else {
                // Only this unpublished fresh binding is rolled back. Its consumed claim is retired.
                session.installPersistentSessionBinding(previousBinding)
                return nil
            }
        }
        // The previous incarnation's presentation evidence never describes the new scope (§4.1/§4.2).
        if let snap = runtimeHost.w25_tabSessionSnapshotSync(forTabID: session.tabID) {
            w25_applyTabSessionSnapshot(snap)
        }
        if sessions[session.tabID] === session {
            transcriptRestoration.invalidateBinding(for: session.tabID)
            if !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
        }
        handleSidebarRefreshBindingMutation(
            tabID: session.tabID,
            sessionID: sessionID
        )
        rebuildAgentSessionLinkSubagentCensus()
        postAgentSessionBindingDidChange(
            tabID: session.tabID,
            previousSessionID: previousSessionID,
            sessionID: sessionID
        )

        if session.tabID == currentTabID {
            publishLoadingTranscriptPresentation(tabID: session.tabID)
        }
        #if DEBUG
            let workspaceMetadataUpdated = switch mutationTarget {
            case .runtimeOnly: false
            case .compareAndSet: true
            }
            perfRecorder.event(
                "agentSessionBinding.mutated",
                tabID: session.tabID,
                fields: [
                    "sessionID": sessionID?.uuidString ?? "nil",
                    "bindingGeneration": binding?.generation.uuidString ?? "nil",
                    "transitionGeneration": String(session.bindingTransitionGeneration),
                    "workspaceMetadataUpdated": String(workspaceMetadataUpdated)
                ]
            )
        #endif
        return binding
    }

    @discardableResult
    func installPersistentSessionBindingUpdatingInferredWorkspace(
        sessionID: UUID?,
        on session: TabSession,
        invalidateAsyncWork: Bool,
        freshCreation: AgentSessionCreationClaim? = nil
    ) -> AgentPersistentSessionBindingIdentity? {
        guard let workspaceManager else {
            return installPersistentSessionBinding(
                sessionID: sessionID,
                on: session,
                mutationTarget: .runtimeOnly,
                invalidateAsyncWork: invalidateAsyncWork,
                freshCreation: freshCreation
            )
        }

        let workspaceID: UUID? = if let activeWorkspaceID = workspaceManager.activeWorkspaceID {
            activeWorkspaceID
        } else if let ownerWorkspaceID = sessionIndexOwner?.workspaceID {
            ownerWorkspaceID
        } else if let snapshotWorkspaceID = lastKnownWorkspaceSnapshot?.id {
            snapshotWorkspaceID
        } else if let tabID = w25_tabID(for: session) {
            workspaceManager.uniqueSessionCarrier(tabID: tabID)?.workspaceID
        } else {
            nil
        }
        guard let workspaceID else { return nil }
        return installPersistentSessionBinding(
            sessionID: sessionID,
            on: session,
            mutationTarget: .compareAndSet(workspaceID: workspaceID),
            invalidateAsyncWork: invalidateAsyncWork,
            freshCreation: freshCreation
        )
    }

    func postAgentSessionBindingDidChange(
        tabID: UUID,
        previousSessionID: UUID?,
        sessionID: UUID?
    ) {
        NotificationCenter.default.post(
            name: .agentSessionBindingDidChange,
            object: self,
            userInfo: [
                "tabID": tabID,
                "windowID": windowID,
                "routeID": runtimeHost.route.identity.routeID,
                "previousSessionID": previousSessionID as Any,
                "sessionID": sessionID as Any
            ]
        )
    }

    /// Single creation point for attaching an Agent session identity to a compose tab.
    @discardableResult
    func ensureSessionBoundToTab(
        _ session: TabSession, onCreated: ((AgentSessionCreationHandle) -> Void)? = nil
    ) -> UUID? {
        if let existing = session.activeAgentSessionID {
            return existing
        }
        guard let workspaceID = workspaceManager?.activeWorkspaceID else { return nil }
        let creation = AgentSessionCreationClaim(workspaceID: workspaceID)
        let binding = w25_withActiveUISyncSuppressed {
            installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: creation.sessionID,
                on: session,
                invalidateAsyncWork: true,
                freshCreation: creation
            )
        }
        syncTranscriptUIState()
        if let handle = creation.creationHandle {
            onCreated?(handle)
        }
        return binding?.sessionID
    }

    /// A point snapshot closes over the target's real tab claims, including claims by another
    /// identity on those tabs. No unrelated carrier or metadata row participates in resolution.
    func makePersistentBindingResolutionSnapshot(for sessionIDs: Set<UUID>) -> PersistentBindingResolutionSnapshot {
        guard let workspaceManager else { return makePersistentBindingResolutionSnapshot() }
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        let index = ownerValidatedSessionIndex
        let directorySnapshot = sessionDirectory.snapshot
        var indexed: [UUID: UUID] = [:]
        var tabIDs: Set<UUID> = []
        for id in sessionIDs {
            if let tabID = index[id]?.tabID {
                indexed[id] = tabID
                tabIDs.insert(tabID)
            }
            for (tabID, snap) in w25_tabSessionSnapshotsByTabID where snap.activeAgentSessionID == id {
                tabIDs.insert(tabID)
            }
            if let scopeID = w25_runtimeScopeID {
                for entry in directorySnapshot.entries(forSessionID: id) where entry.scopeID == scopeID {
                    tabIDs.insert(entry.tabID)
                }
            }
        }
        let persisted = workspaceManager.sessionBindingCarrierSnapshot(sessionIDs: sessionIDs, additionalTabIDs: tabIDs)
        tabIDs.formUnion(persisted.claims.keys)
        var live: [UUID: UUID] = [:]
        for tabID in tabIDs {
            #if DEBUG
                test_persistentBindingClaimRowsVisited += 1
            #endif
            if let id = w25_tabSessionSnapshotsByTabID[tabID]?.activeAgentSessionID
                ?? w25_runtimeScopeID.flatMap({ directorySnapshot.entry(scopeID: $0, tabID: tabID)?.sessionID })
            {
                live[tabID] = id
            }
        }
        return persistentBindingSnapshot(
            liveClaimsByTabID: live, workspaceClaimsByTabID: persisted.claims,
            indexedTabIDBySessionID: indexed, composeTabIDs: persisted.composeTabIDs
        )
    }

    private func persistentBindingSnapshot(
        liveClaimsByTabID: [UUID: UUID], workspaceClaimsByTabID: [UUID: Set<UUID>],
        indexedTabIDBySessionID: [UUID: UUID], composeTabIDs: Set<UUID>
    ) -> PersistentBindingResolutionSnapshot {
        var claimedTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        var conflictingTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        for (tabID, sessionID) in liveClaimsByTabID {
            claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
        }
        for (tabID, persistedClaims) in workspaceClaimsByTabID {
            for sessionID in persistedClaims {
                claimedTabIDsBySessionID[sessionID, default: []].insert(tabID)
            }
            if persistedClaims.count > 1 || liveClaimsByTabID[tabID].map({ !persistedClaims.isEmpty && !persistedClaims.contains($0) }) == true {
                for sessionID in persistedClaims {
                    conflictingTabIDsBySessionID[sessionID, default: []].insert(tabID)
                }
                if let liveID = liveClaimsByTabID[tabID] {
                    conflictingTabIDsBySessionID[liveID, default: []].insert(tabID)
                }
            }
        }
        return PersistentBindingResolutionSnapshot(
            liveClaimsByTabID: liveClaimsByTabID, workspaceClaimsByTabID: workspaceClaimsByTabID,
            claimedTabIDsBySessionID: claimedTabIDsBySessionID, conflictingTabIDsBySessionID: conflictingTabIDsBySessionID,
            indexedTabIDBySessionID: indexedTabIDBySessionID, composeTabIDs: composeTabIDs
        )
    }

    func makePersistentBindingResolutionSnapshot() -> PersistentBindingResolutionSnapshot {
        #if DEBUG
            test_persistentBindingResolutionSnapshotBuildCount &+= 1
        #endif
        var liveClaimsByTabID: [UUID: UUID] = [:]
        for (tabID, snap) in w25_tabSessionSnapshotsByTabID {
            if let sessionID = snap.activeAgentSessionID {
                liveClaimsByTabID[tabID] = sessionID
            }
        }
        if let scopeID = w25_runtimeScopeID {
            for entry in sessionDirectory.snapshot.entries(inScope: scopeID) where liveClaimsByTabID[entry.tabID] == nil {
                if let sessionID = entry.sessionID {
                    liveClaimsByTabID[entry.tabID] = sessionID
                }
            }
        }
        var workspaceClaimsByTabID: [UUID: Set<UUID>] = [:]
        var composeTabIDs = Set<UUID>()

        let workspaces = workspaceManager?.workspaces ?? lastKnownWorkspaceSnapshot.map { [$0] } ?? []
        for workspace in workspaces where workspace.consolidatedIntoWorkspaceID == nil {
            for tab in workspace.composeTabs {
                if workspaceManager != nil {
                    composeTabIDs.insert(tab.id)
                }
                if let claimedSessionID = tab.activeAgentSessionID {
                    workspaceClaimsByTabID[tab.id, default: []].insert(claimedSessionID)
                }
            }
            for stashed in workspace.stashedTabs {
                if let claimedSessionID = stashed.tab.activeAgentSessionID {
                    workspaceClaimsByTabID[stashed.tab.id, default: []].insert(claimedSessionID)
                }
            }
        }

        return persistentBindingSnapshot(
            liveClaimsByTabID: liveClaimsByTabID,
            workspaceClaimsByTabID: workspaceClaimsByTabID,
            indexedTabIDBySessionID: ownerValidatedSessionIndex.mapValues(\.tabID),
            composeTabIDs: composeTabIDs
        )
    }

    func persistentBindingResolution(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        let authoritativeCandidates = snapshot.claimedTabIDsBySessionID[sessionID] ?? []
        let conflictingTabIDs = snapshot.conflictingTabIDsBySessionID[sessionID] ?? []

        if !conflictingTabIDs.isEmpty || authoritativeCandidates.count > 1 {
            let candidates = authoritativeCandidates.union(conflictingTabIDs).sorted { $0.uuidString < $1.uuidString }
            #if DEBUG
                perfRecorder.event(
                    "mcp.routing.ambiguousAgentSession",
                    fields: [
                        "sessionID": sessionID.uuidString,
                        "candidateTabIDs": candidates.map(\.uuidString).joined(separator: ","),
                        "conflictingTabIDs": conflictingTabIDs.map(\.uuidString).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return .ambiguous(tabIDs: candidates)
        }
        if let tabID = authoritativeCandidates.first {
            return .unique(tabID: tabID)
        }
        if includeIndexFallback,
           let indexedTabID = snapshot.indexedTabIDBySessionID[sessionID],
           snapshot.composeTabIDs.contains(indexedTabID),
           snapshot.liveClaimsByTabID[indexedTabID] == nil,
           snapshot.workspaceClaimsByTabID[indexedTabID]?.isEmpty != false
        {
            return .unique(tabID: indexedTabID)
        }
        return .notFound
    }

    func persistentBindingResolution(
        for sessionID: UUID,
        includeIndexFallback: Bool = true
    ) -> PersistentBindingResolution {
        persistentBindingResolution(
            for: sessionID,
            using: makePersistentBindingResolutionSnapshot(for: [sessionID]),
            includeIndexFallback: includeIndexFallback
        )
    }

    func ambiguousAgentSessionError() -> MCPError {
        MCPError.invalidParams(
            "ambiguous_agent_session: The requested agent session is bound to multiple tabs."
        )
    }

    func authoritativeLiveSession(for sessionID: UUID) throws -> TabSession? {
        try authoritativeLiveSession(for: sessionID, using: makePersistentBindingResolutionSnapshot(for: [sessionID]))
    }

    /// Fresh rich liveness values sharing one carrier census, for synchronous inventory projection.
    func authoritativeLiveSessions(for sessionIDs: Set<UUID>) -> [UUID: Result<TabSession?, Error>] {
        guard !sessionIDs.isEmpty else { return [:] }
        let snapshot = makePersistentBindingResolutionSnapshot(for: sessionIDs)
        return Dictionary(uniqueKeysWithValues: sessionIDs.map { id in
            (id, Result { try authoritativeLiveSession(for: id, using: snapshot) })
        })
    }

    /// Immutable observations from one synchronous binding census. Never retain these across an
    /// await or mutation as an authority proof; each operation must take a fresh census.
    typealias AuthoritativeLiveSessionState = AgentModeAuthoritativeLiveSessionState

    func authoritativeLiveSessionStates(for sessionIDs: Set<UUID>) -> [UUID: AuthoritativeLiveSessionState] {
        authoritativeLiveSessionCensus(for: sessionIDs).states
    }

    /// Rich liveness values and their states observed from one binding census, for a read that needs
    /// both (runtime owners and liveness accounting) without building a second census in the same turn.
    struct AuthoritativeLiveSessionCensus {
        let sessions: [UUID: Result<TabSession?, Error>]
        /// Observed when the census is taken, never re-derived later from a mutated session.
        let states: [UUID: AuthoritativeLiveSessionState]
    }

    func authoritativeLiveSessionCensus(for sessionIDs: Set<UUID>) -> AuthoritativeLiveSessionCensus {
        let sessions = authoritativeLiveSessions(for: sessionIDs)
        return AuthoritativeLiveSessionCensus(sessions: sessions, states: sessions.mapValues { result in
            switch result {
            case let .success(session?):
                if let tabID = w25_tabID(for: session) {
                    let running = w25_tabSessionSnapshotsByTabID[tabID]?.runState.isActive
                        ?? tabsWithActiveAgentRun.contains(tabID)
                    return running ? .running : .idle
                }
                return .idle
            case .success(nil): return .notFound
            case .failure: return .ambiguous
            }
        })
    }

    func authoritativeLiveSession(
        for sessionID: UUID,
        using snapshot: PersistentBindingResolutionSnapshot
    ) throws -> TabSession? {
        switch persistentBindingResolution(for: sessionID, using: snapshot) {
        case let .unique(tabID):
            let boundID = w25_tabSessionSnapshotsByTabID[tabID]?.activeAgentSessionID
                ?? w25_runtimeScopeID.flatMap { sessionDirectory.snapshot.entry(scopeID: $0, tabID: tabID)?.sessionID }
            guard let session = sessions[tabID], boundID == sessionID else { return nil }
            return session
        case .notFound:
            return nil
        case .ambiguous:
            throw ambiguousAgentSessionError()
        }
    }

    func persistentBindingTransitionIsCurrent(_ token: PersistentBindingTransitionToken) -> Bool {
        guard let snapshot = w25_tabSessionSnapshotsByTabID[token.tabID] else { return false }
        return snapshot.tabID == token.tabID
            && snapshot.sessionObjectID == token.sessionIdentity
            && snapshot.persistentBinding == token.binding
            && snapshot.bindingTransitionGeneration == token.transitionGeneration
            && snapshot.sourceItemsRevision == token.sourceItemsRevision
    }

    private func bindingHasSynchronousOwnership(_ session: TabSession) -> Bool {
        guard let tabID = w25_tabID(for: session),
              let snapshot = w25_tabSessionSnapshotsByTabID[tabID]
        else { return false }
        return snapshot.hasActiveRunOwnership
            || snapshot.runState.isActive
            || snapshot.isMCPControlled
            || snapshot.hasBindingBlockingInteraction
    }

    private func bindingHasOwnership(tabID: UUID, sessionID: UUID?) async -> Bool {
        if await runtimeHost.w25_hasSynchronousOwnership(tabID: tabID) {
            return true
        }
        guard let sessionID else { return false }
        return await AgentRunSessionStore.hasActiveRegistration(sessionID: sessionID)
    }

    @discardableResult
    func rebindPersistentSession(
        _ requestedSessionID: UUID,
        to targetSession: TabSession,
        expectedTransition: PersistentBindingTransitionToken? = nil,
        requiresHydration: Bool = false,
        workspaceLink: Bool = false,
        visitIntent: UUID? = nil,
        bindingCommitIsCurrent: (@MainActor () -> Bool)? = nil
    ) async throws -> AgentPersistentSessionBindingIdentity {
        guard let targetTabID = w25_tabID(for: targetSession) else {
            throw PersistentBindingMutationError.staleTransition
        }
        let owners = preparedSessionRuntimes
        let intent = visitIntent
        func visitIsCurrent() async -> Bool {
            guard let intent, let owners else { return true }
            return await runtimeHost.w25_isRuntimeVisitIntentCurrent(owners, sessionID: requestedSessionID, intent: intent)
        }
        guard await visitIsCurrent() else { throw PersistentBindingMutationError.staleTransition }
        func checkPreparedOwner() async throws {
            if workspaceLink, let owners,
               await runtimeHost.w25_hasPreparedRuntime(owners, sessionID: requestedSessionID)
            {
                throw PersistentBindingMutationError.blockedByOwnership
            }
        }
        try await checkPreparedOwner()
        if !workspaceLink,
           let owners,
           await !(owners.releasePreparedOversightOwnerForVisit(sessionID: requestedSessionID, preparingReplacement: false))
        {
            if let workspace = workspaceManager?.activeWorkspace {
                let expectedVisibleID = workspaceManager?.activeAgentSessionID(forTabID: targetTabID)
                await runtimeHost.w25_queuePreparedRuntimeVisit(owners, sessionID: requestedSessionID, intent: intent) { [weak self] in
                    await self?.w25_resumeQueuedPreparedRuntimeVisit(
                        targetTabID: targetTabID,
                        requestedSessionID: requestedSessionID,
                        workspace: workspace,
                        expectedVisibleID: expectedVisibleID,
                        intent: intent
                    )
                }
            }
            throw PersistentBindingMutationError.blockedByOwnership
        }
        guard await visitIsCurrent() else { throw PersistentBindingMutationError.staleTransition }

        let existingSourceTabID: UUID? = switch persistentBindingResolution(for: requestedSessionID) {
        case let .unique(tabID): tabID
        case .notFound: nil
        case .ambiguous: throw ambiguousAgentSessionError()
        }
        let sourceTabID = existingSourceTabID == targetTabID ? nil : existingSourceTabID

        let pre = try await runtimeHost.w25_checkRebindPreconditions(
            targetTabID: targetTabID,
            requestedSessionID: requestedSessionID,
            sourceTabID: sourceTabID,
            expectedTransition: expectedTransition,
            approvalStore: applyEditsApprovalStore
        )
        if let alreadyBound = pre.alreadyBound {
            return alreadyBound
        }
        let targetCurrentSessionID = pre.targetCurrentSessionID
        let targetToken = pre.targetToken
        let sourceToken = pre.sourceToken
        let sourceReadiness = pre.sourceReadiness
        let sourceWorkspaceID = workspaceManager?.activeWorkspaceID
        var transitionsFinished = false
        func finishTransitions() async {
            guard !transitionsFinished else { return }
            transitionsFinished = true
            let sourceWorkspaceBindingMatches: Bool = if let sourceTabID, let sourceToken, let sourceWorkspaceID {
                workspaceManager?.activeWorkspaceID == sourceWorkspaceID
                    && workspaceManager?.activeAgentSessionID(
                        forTabID: sourceTabID,
                        inWorkspaceID: sourceWorkspaceID
                    ) == sourceToken.binding?.sessionID
            } else {
                false
            }
            await runtimeHost.w25_finishRebindTransitions(
                targetTabID: targetTabID,
                targetTransitionGeneration: targetToken.transitionGeneration,
                sourceTabID: sourceTabID,
                sourceToken: sourceToken,
                sourceReadiness: sourceReadiness,
                sourceWorkspaceBindingMatches: sourceWorkspaceBindingMatches
            )
            if let snap = await runtimeHost.w25_tabSessionSnapshot(forTabID: targetTabID) {
                w25_applyTabSessionSnapshot(snap)
            }
            if let sourceTabID, let snap = await runtimeHost.w25_tabSessionSnapshot(forTabID: sourceTabID) {
                w25_applyTabSessionSnapshot(snap)
            }
        }

        do {
            try await checkPreparedOwner()
            guard await visitIsCurrent() else { throw PersistentBindingMutationError.staleTransition }

            if await bindingHasOwnership(tabID: targetTabID, sessionID: targetCurrentSessionID) {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            try await checkPreparedOwner()
            if let sourceTabID,
               await bindingHasOwnership(tabID: sourceTabID, sessionID: requestedSessionID)
            {
                throw PersistentBindingMutationError.blockedByOwnership
            }

            try await checkPreparedOwner()
            guard await visitIsCurrent(),
                  await runtimeHost.w25_persistentBindingTransitionIsCurrent(targetToken)
            else {
                throw PersistentBindingMutationError.staleTransition
            }
            if let sourceToken,
               await !runtimeHost.w25_persistentBindingTransitionIsCurrent(sourceToken)
            {
                throw PersistentBindingMutationError.staleTransition
            }
            let targetHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
                sessionID: targetCurrentSessionID ?? requestedSessionID
            )
            try await checkPreparedOwner()
            guard await !runtimeHost.w25_hasSynchronousOwnership(tabID: targetTabID),
                  !targetHasRegistration
            else {
                throw PersistentBindingMutationError.blockedByOwnership
            }
            if let sourceTabID {
                let sourceHasRegistration = await AgentRunSessionStore.hasActiveRegistration(
                    sessionID: requestedSessionID
                )
                try await checkPreparedOwner()
                guard await !runtimeHost.w25_hasSynchronousOwnership(tabID: sourceTabID),
                      !sourceHasRegistration
                else {
                    throw PersistentBindingMutationError.blockedByOwnership
                }
            }

            #if DEBUG
                await test_afterRebindOwnershipChecks?()
            #endif
            func validateVisibleBindings() throws {
                guard let workspaceManager else { return }
                guard workspaceManager.activeAgentSessionID(forTabID: targetTabID) == targetCurrentSessionID else {
                    throw PersistentBindingMutationError.staleTransition
                }
                if let sourceTabID {
                    guard workspaceManager.activeAgentSessionID(forTabID: sourceTabID) == requestedSessionID else {
                        throw PersistentBindingMutationError.staleTransition
                    }
                }
            }
            func validateRebindCommit() async throws {
                let sourceCurrent: Bool = if let sourceToken {
                    await runtimeHost.w25_persistentBindingTransitionIsCurrent(sourceToken)
                } else {
                    true
                }
                guard !Task.isCancelled, !hasPreparedForWindowClose,
                      await visitIsCurrent(),
                      bindingCommitIsCurrent?() != false,
                      workspaceManager?.activeWorkspaceID == sourceWorkspaceID,
                      !workspaceLink || workspaceManager?.isSwitchingWorkspace == false,
                      await runtimeHost.w25_persistentBindingTransitionIsCurrent(targetToken),
                      sourceCurrent
                else { throw PersistentBindingMutationError.staleTransition }
                if let owners, await runtimeHost.w25_hasPreparedRuntime(owners, sessionID: requestedSessionID) {
                    throw PersistentBindingMutationError.blockedByOwnership
                }
                guard await !runtimeHost.w25_hasSynchronousOwnership(tabID: targetTabID) else {
                    throw PersistentBindingMutationError.blockedByOwnership
                }
                if let sourceTabID, await runtimeHost.w25_hasSynchronousOwnership(tabID: sourceTabID) {
                    throw PersistentBindingMutationError.blockedByOwnership
                }
                try validateVisibleBindings()
            }
            try await validateRebindCommit()
            if let targetCurrentSessionID, targetCurrentSessionID != requestedSessionID {
                await releaseSessionWorktreeOwnership(sessionID: targetCurrentSessionID)
                #if DEBUG
                    await test_afterRebindWorktreeRelease?()
                #endif
                try await validateRebindCommit()
            }

            if let sourceTabID {
                _ = await w25_installPersistentSessionBindingUpdatingInferredWorkspace(
                    sessionID: nil,
                    tabID: sourceTabID,
                    invalidateAsyncWork: true
                )
                guard await runtimeHost.w25_activeSessionID(forTabID: sourceTabID) == nil else {
                    throw PersistentBindingMutationError.staleTransition
                }
            }

            if requiresHydration {
                await runtimeHost.w25_markTabNeedsPersistedReload(tabID: targetTabID)
            }
            let installResult = await w25_installPersistentSessionBindingUpdatingInferredWorkspace(
                sessionID: requestedSessionID,
                tabID: targetTabID,
                invalidateAsyncWork: true
            )
            guard let binding = installResult.binding, binding.sessionID == requestedSessionID else {
                if let sourceTabID {
                    _ = await w25_installPersistentSessionBindingUpdatingInferredWorkspace(
                        sessionID: requestedSessionID,
                        tabID: sourceTabID,
                        invalidateAsyncWork: true
                    )
                }
                throw PersistentBindingMutationError.staleTransition
            }
            await finishTransitions()
            return binding
        } catch {
            await finishTransitions()
            throw error
        }
    }

    func loadSessionFromDisk(
        for session: TabSession,
        admittedAttempt: AgentPersistedLoadAttempt? = nil
    ) async {
        guard let tabID = w25_tabID(for: session) else { return }
        let expectedRecordMatchesLoading = admittedAttempt.map { attempt in
            transcriptRestoration.record(for: tabID)?.phase == .loading(attempt)
                && attempt.scope == transcriptPresentationScope(for: session)
        } ?? true
        let loadStart = await runtimeHost.w25_captureHydrationLoadStart(
            tabID: tabID,
            admittedAttempt: admittedAttempt,
            expectedRecordMatchesLoading: expectedRecordMatchesLoading
        )
        #if DEBUG
            let loadStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let debugStartRevision = loadStart.startRevision
            let debugExpectedSessionID = explicitActiveSessionID(for: tabID)
            func logLoadTask(outcome: String) {
                restorePerfRecorder.event(
                    "agentSessionHydration.loadTask",
                    fields: [
                        "windowID": "\(windowID)",
                        "tabID": restorePerfRecorder.shortID(tabID),
                        "sessionID": restorePerfRecorder.shortID(debugExpectedSessionID),
                        "outcome": outcome,
                        "startRevision": "\(debugStartRevision)",
                        "duration": loadStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        if let existingTask = loadStart.existingTask {
            Self.logCodexDebug("[AgentModeVM][PersistedLoad] join inflight tab=\(tabID)")
            await existingTask.value
            #if DEBUG
                logLoadTask(outcome: "joinedExistingTask")
            #endif
            return
        }
        if loadStart.shouldSkip {
            #if DEBUG
                logLoadTask(outcome: "skipped")
            #endif
            return
        }
        if isCurrentAttemptProducerUnwinding(session) {
            #if DEBUG
                logLoadTask(outcome: "currentAttemptUnwinding")
            #endif
            return
        }
        if admittedAttempt == nil, isCurrentCancelledSavedOutcome(session) {
            #if DEBUG
                logLoadTask(outcome: "currentCancelledOutcome")
            #endif
            return
        }
        let startRevision = loadStart.startRevision
        let hydrationToken = loadStart.hydrationToken
        let hydration: AgentSessionHydrationRuntime.Attempt?
        let loadAttempt: AgentPersistedLoadAttempt?
        if let admittedAttempt {
            guard loadStart.captureSucceeded, let commitToken = hydrationToken else {
                if !loadStart.isRetiring {
                    settleCancelledSavedLoadAttempt(for: session, attempt: admittedAttempt)
                }
                return
            }
            guard let captured = await runtimeHost.w25_captureHydrationAttempt(
                tabID: tabID,
                transition: commitToken.transition
            ) else {
                if !loadStart.isRetiring {
                    settleCancelledSavedLoadAttempt(for: session, attempt: admittedAttempt)
                }
                return
            }
            hydration = captured
            loadAttempt = admittedAttempt
        } else {
            if let hydrationToken {
                guard loadStart.captureSucceeded,
                      let captured = await runtimeHost.w25_captureHydrationAttempt(
                          tabID: tabID,
                          transition: hydrationToken.transition
                      )
                else {
                    settleUnstartedPersistedLoadFailure(
                        for: session,
                        commitToken: hydrationToken,
                        startRevision: startRevision
                    )
                    #if DEBUG
                        logLoadTask(outcome: "captureUnavailable")
                    #endif
                    return
                }
                hydration = captured
            } else {
                hydration = nil
            }
            loadAttempt = hydrationToken.flatMap {
                admitSavedLoadAttempt(for: session, commitToken: $0, sourceItemsRevision: startRevision)
            }
        }
        let expectedSessionID = hydrationToken?.requestedSessionID
        let loadOperationID = UUID()
        let persistedLoadTask = Task { [weak self, loadAttempt] in
            guard let self else { return }
            #if DEBUG
                if hydration != nil { await test_beforePersistedHydrationExecution?() }
            #endif
            await performPersistedSessionLoad(
                for: session,
                hydrationToken: hydrationToken,
                hydration: hydration,
                startRevision: startRevision,
                attempt: loadAttempt,
                loadOperationID: loadOperationID
            )
        }
        await runtimeHost.w25_beginPersistedLoadTask(
            tabID: tabID,
            loadOperationID: loadOperationID,
            task: persistedLoadTask
        )
        if let loadAttempt,
           sessions[tabID] === session,
           loadAttempt.scope == transcriptPresentationScope(for: session)
        {
            transcriptRestoration.trackProducer(persistedLoadTask, attempt: loadAttempt)
        }
        Self.logCodexDebug(
            "[AgentModeVM][PersistedLoad] start tab=\(tabID) revision=\(startRevision) sessionID=\(expectedSessionID?.uuidString ?? "nil")"
        )
        await persistedLoadTask.value
        await runtimeHost.w25_finishPersistedLoadTask(
            tabID: tabID,
            loadOperationID: loadOperationID,
            task: persistedLoadTask
        )
        transcriptRestoration.finishProducer(persistedLoadTask, tabID: tabID)
        #if DEBUG
            logLoadTask(outcome: "createdTaskComplete")
        #endif
    }
}
