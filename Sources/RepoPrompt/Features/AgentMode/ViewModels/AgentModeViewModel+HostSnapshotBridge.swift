import Combine
import Foundation
import MCP
import os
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

// MARK: - W25 Main-Actor Snapshot Bridge & Host Bootstrap

extension AgentModeViewModel {
    func w25_tabID(for session: TabSession?) -> UUID? {
        guard let session else { return nil }
        let objectID = ObjectIdentifier(session)
        if let cached = w25_tabIDBySessionObjectID[objectID] {
            return cached
        }
        if let match = w25_cachedSessionsByTabID.first(where: { $0.value === session })?.key {
            w25_tabIDBySessionObjectID[objectID] = match
            return match
        }
        return nil
    }

    private func matchesLiveSession(_ snapshot: W25TabSessionSnapshot, _ session: TabSession) -> Bool {
        guard snapshot.sessionObjectID == ObjectIdentifier(session) else { return false }
        guard let mirror = session.liveProjectionMirror() else { return snapshot.persistentBinding == nil }
        return snapshot.persistentBinding == mirror.persistentBinding
            && snapshot.bindingTransitionGeneration == mirror.bindingTransitionGeneration
    }

    private func clearReplacedTabCaches(_ previous: W25TabSessionSnapshot, next: W25TabSessionSnapshot?) {
        guard previous.sessionObjectID != next?.sessionObjectID || previous.persistentBinding != next?.persistentBinding else { return }
        ui.statusPills.clearTabCaches(for: previous.tabID, ownedBy: previous)
        if previous.sessionObjectID != next?.sessionObjectID {
            w25_tabIDBySessionObjectID[previous.sessionObjectID] = nil
        }
    }

    func w25_applyTabSessionSnapshot(_ snapshot: W25TabSessionSnapshot, staging: TabSession? = nil) {
        w25_applySessionSnapshotChange(tabID: snapshot.tabID, returning: snapshot, staging: staging)
    }

    private func publishTabSessionSnapshot(_ snapshot: W25TabSessionSnapshot) {
        if let previous = w25_tabSessionSnapshotsByTabID[snapshot.tabID] {
            clearReplacedTabCaches(previous, next: snapshot)
        }
        let scopeID = w25_runtimeScopeID ?? runtimeHost.scope.id
        if let prevSessionID = w25_tabSessionSnapshotsByTabID[snapshot.tabID]?.activeAgentSessionID,
           prevSessionID != snapshot.activeAgentSessionID,
           Self.w25_liveWorktreeBindingsBySessionID[prevSessionID]?.scopeID == scopeID
        {
            Self.w25_liveWorktreeBindingsBySessionID.removeValue(forKey: prevSessionID)
        }
        w25_tabSessionSnapshotsByTabID[snapshot.tabID] = snapshot
        w25_tabIDBySessionObjectID[snapshot.sessionObjectID] = snapshot.tabID
        w25_pendingWorktreeMergeReviewByTabID[snapshot.tabID] = snapshot.pendingWorktreeMergeReview
        w25_activeWorktreeMergeConflictByTabID[snapshot.tabID] = snapshot.activeWorktreeMergeConflict
        if let sessionID = snapshot.activeAgentSessionID, snapshot.hasLoadedPersistedState {
            Self.w25_liveWorktreeBindingsBySessionID[sessionID] = W25LiveWorktreeBindingCacheEntry(
                scopeID: scopeID,
                transitionInProgress: snapshot.isWorktreeBindingTransitionInProgress,
                bindings: snapshot.worktreeBindings,
                workspaceFileContextStore: promptManager?.workspaceFileContextStore
            )
        }
    }

    func installRuntimeSessionAsync(_ session: TabSession, ifCurrent: @MainActor () -> Bool = { true }) async {
        await w25_sessionMutationTailTask?.value
        guard ifCurrent() else { return }
        let host = runtimeHost
        let previous = w25_cachedSessionsByTabID
        let snapshot = await host.w25_installSessionSync(session)
        guard runtimeHost === host else { return }
        applyRuntimeSessionMutation(syncAttachments: false) {
            w25_applyTabSessionSnapshot(snapshot)
        }
        await synchronizeRunPresentationAttachmentsAsync(previous: previous)
    }

    func removeRuntimeSession(tabID: UUID) {
        let host = runtimeHost
        let scopeID = w25_runtimeScopeID ?? host.scope.id
        let original = sessions[tabID]
        host.w25_removeCachedTabSync(tabID: tabID)
        ui.transcript.clearObservedRestorationRecoveryNotice(for: tabID)
        applyRuntimeSessionMutation(removing: { $0 == tabID }) {
            if let prev = w25_tabSessionSnapshotsByTabID[tabID], let sessionID = prev.activeAgentSessionID,
               Self.w25_liveWorktreeBindingsBySessionID[sessionID]?.scopeID == scopeID
            {
                Self.w25_liveWorktreeBindingsBySessionID.removeValue(forKey: sessionID)
            }
            if let removed = w25_cachedSessionsByTabID.removeValue(forKey: tabID) {
                host.scope.markPendingRemoval(removed)
                w25_tabIDBySessionObjectID.removeValue(forKey: ObjectIdentifier(removed))
            }
            w25_tabSessionSnapshotsByTabID.removeValue(forKey: tabID)
            w25_pendingWorktreeMergeReviewByTabID.removeValue(forKey: tabID)
            w25_activeWorktreeMergeConflictByTabID.removeValue(forKey: tabID)
        }
        let prior = w25_sessionMutationTailTask
        w25_sessionMutationTailTask = Task { [weak host] in
            await prior?.value
            await host?.w25_removeSession(tabID: tabID, matching: original)
        }
    }

    func clearRuntimeSessions() {
        let host = runtimeHost
        let scopeID = w25_runtimeScopeID ?? host.scope.id
        host.w25_clearCachedTabsSync()
        ui.transcript.clearAllObservedRestorationRecoveryNotices()
        applyRuntimeSessionMutation(removing: { _ in true }) {
            Self.w25_removeLiveWorktreeBindings(forScopeID: scopeID)
            for removed in w25_cachedSessionsByTabID.values {
                host.scope.markPendingRemoval(removed)
            }
            w25_cachedSessionsByTabID.removeAll()
            w25_tabIDBySessionObjectID.removeAll()
            w25_tabSessionSnapshotsByTabID.removeAll()
            w25_pendingWorktreeMergeReviewByTabID.removeAll()
            w25_activeWorktreeMergeConflictByTabID.removeAll()
        }
        let prior = w25_sessionMutationTailTask
        w25_sessionMutationTailTask = Task { [weak host] in
            await prior?.value
            await host?.w25_clearAllSessions()
        }
    }

    func w25_applySessionSnapshotChange(tabID: UUID, returning: W25TabSessionSnapshot? = nil, staging: TabSession? = nil) {
        let (live, cached) = runtimeHost.w25SnapshotCache.withLock { ($0.sessionsByTabID[tabID], $0.tabSnapshots[tabID]) }
        if let live, !runtimeHost.scope.isPendingRemoval(live) {
            // A direct result can have newer metadata than the last notification.
            guard let snapshot = returning ?? cached, matchesLiveSession(snapshot, live) else { return }
            publishTabSessionSnapshot(snapshot)
            w25_cachedSessionsByTabID[tabID] = live
        } else if let returning {
            // Fresh creation prepares the binding before installing the writer.
            guard let staging, live == nil, sessions[tabID] == nil, !runtimeHost.scope.isPendingRemoval(staging),
                  matchesLiveSession(returning, staging) else { return }
            publishTabSessionSnapshot(returning)
        } else {
            ui.statusPills.clearTabCaches(for: tabID)
            let scopeID = w25_runtimeScopeID ?? runtimeHost.scope.id
            if let prev = w25_tabSessionSnapshotsByTabID.removeValue(forKey: tabID),
               let prevSessionID = prev.activeAgentSessionID,
               Self.w25_liveWorktreeBindingsBySessionID[prevSessionID]?.scopeID == scopeID
            {
                Self.w25_liveWorktreeBindingsBySessionID.removeValue(forKey: prevSessionID)
            }
            w25_pendingWorktreeMergeReviewByTabID.removeValue(forKey: tabID)
            w25_activeWorktreeMergeConflictByTabID.removeValue(forKey: tabID)
            if let removed = w25_cachedSessionsByTabID.removeValue(forKey: tabID) {
                w25_tabIDBySessionObjectID.removeValue(forKey: ObjectIdentifier(removed))
            }
        }
    }

    /// A queued notification can arrive after another install or removal. Read membership and
    /// metadata together at delivery, including changes published by single-tab notifications.
    func w25_applyAllTabSessionSnapshots() {
        let host = runtimeHost
        var (liveSessions, snapshots) = host.w25SnapshotCache.withLock { ($0.sessionsByTabID, $0.tabSnapshots) }
        for (tabID, session) in liveSessions {
            if host.scope.isPendingRemoval(session) {
                liveSessions[tabID] = nil
                snapshots[tabID] = nil
            } else if let snapshot = snapshots[tabID], !matchesLiveSession(snapshot, session) {
                // A rebind can reach the presenter ahead of the host's next cache refresh.
                snapshots[tabID] = w25_tabSessionSnapshotsByTabID[tabID].flatMap { matchesLiveSession($0, session) ? $0 : nil }
            }
        }
        for (tabID, previous) in w25_tabSessionSnapshotsByTabID {
            clearReplacedTabCaches(previous, next: snapshots[tabID])
        }
        let scopeID = host.scope.id
        Self.w25_removeLiveWorktreeBindings(forScopeID: scopeID)
        w25_tabIDBySessionObjectID.removeAll(keepingCapacity: true)
        w25_tabSessionSnapshotsByTabID = snapshots
        var newPendingReviews: [UUID: PendingWorktreeMergeReview] = [:]
        var newActiveConflicts: [UUID: AgentSessionWorktreeMergeOperation] = [:]
        for (tabID, snapshot) in snapshots {
            w25_tabIDBySessionObjectID[snapshot.sessionObjectID] = tabID
            if let review = snapshot.pendingWorktreeMergeReview {
                newPendingReviews[tabID] = review
            }
            if let conflict = snapshot.activeWorktreeMergeConflict {
                newActiveConflicts[tabID] = conflict
            }
            if let sessionID = snapshot.activeAgentSessionID, snapshot.hasLoadedPersistedState {
                Self.w25_liveWorktreeBindingsBySessionID[sessionID] = W25LiveWorktreeBindingCacheEntry(
                    scopeID: scopeID,
                    transitionInProgress: snapshot.isWorktreeBindingTransitionInProgress,
                    bindings: snapshot.worktreeBindings,
                    workspaceFileContextStore: promptManager?.workspaceFileContextStore
                )
            }
        }
        w25_pendingWorktreeMergeReviewByTabID = newPendingReviews
        w25_activeWorktreeMergeConflictByTabID = newActiveConflicts
        w25_cachedSessionsByTabID = liveSessions
    }

    func w25_applyBootstrapSnapshot(_ snapshot: W25HostBootstrapSnapshot) {
        guard snapshot.scopeID == runtimeHost.scope.id else { return }
        w25_sessionDirectory = snapshot.directory
        w25_runtimeScopeID = snapshot.scopeID
        w25_cachedSkillCatalog = snapshot.skillCatalog
        w25_workspaceActivation = snapshot.workspaceActivation
        w25_presentedActivationsByScopeID = w25_presentedActivationsByScopeID.filter { $0.value.value != nil }
        w25_presentedActivationsByScopeID[snapshot.scopeID] = .init(value: snapshot.workspaceActivation)
        w25_isHostPreservable = snapshot.isPreservable
        w25_hostIsRetiring = snapshot.isRetiring
        w25_saveInFlightSessionIDs = snapshot.saveInFlightSessionIDs
        w25_applyAllTabSessionSnapshots()
    }

    func w25_captureWorkspaceInputs() -> W25HostWorkspaceInputs {
        w25_syncPresentationWindowState()
        let activeWorkspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        var workspacesByID: [UUID: WorkspaceModel] = [:]
        if let manager = workspaceManager {
            for workspace in manager.workspaces {
                workspacesByID[workspace.id] = workspace
            }
        }
        if let activeWorkspace {
            workspacesByID[activeWorkspace.id] = activeWorkspace
        }
        var tabNamesByID: [UUID: String] = [:]
        if let tabs = promptManager?.currentComposeTabs {
            for tab in tabs {
                tabNamesByID[tab.id] = tab.name
            }
        }
        if let activeWorkspace {
            for tab in activeWorkspace.composeTabs where tabNamesByID[tab.id] == nil {
                tabNamesByID[tab.id] = tab.name
            }
        }
        var sessionNamesBySessionID: [UUID: String] = [:]
        for (sessionID, entry) in ownerValidatedSessionIndex {
            sessionNamesBySessionID[sessionID] = entry.name
        }
        let storageDir: URL? = activeWorkspace?.customStoragePath
        var displayNames: [String: String] = [:]
        let currentKey = "\(selectedAgent.rawValue)|\(selectedModelRaw)"
        displayNames[currentKey] = inputBarModelDisplayName(rawModel: selectedModelRaw, agentKind: selectedAgent)
        return W25HostWorkspaceInputs(
            activeWorkspace: activeWorkspace,
            workspacesByID: workspacesByID,
            activeWorkspaceID: workspaceManager?.activeWorkspaceID
                ?? activeWorkspaceIDForSessionIndexOwnership
                ?? activeWorkspace?.id,
            workspacePaths: currentWorkspacePaths(),
            fallbackWorkspacePath: workspacePathProvider(),
            declaredRepoPaths: activeWorkspace?.repoPaths ?? [],
            storageDirectory: storageDir,
            tabNamesByID: tabNamesByID,
            sessionNamesBySessionID: sessionNamesBySessionID,
            workspaceFileContextStore: workspaceFileContextStore,
            agentAvailability: promptManager?.apiSettingsViewModel?.agentAvailability,
            agentAvailabilityProvider: { [weak settings = promptManager?.apiSettingsViewModel] in
                settings?.agentAvailabilitySnapshot
            },
            liveCarrierSnapshotProvider: { [weak workspaceManager] in
                workspaceManager?.w25_carrierSnapshot()
            },
            suppressesAgentSessionPersistence: suppressesAgentSessionPersistence,
            bypassesSuppressionForTesting: bypassesAgentSessionPersistenceSuppressionForTesting,
            isRestoringState: isRestoringState,
            currentTabID: currentTabID,
            currentTabProvider: { [state = w25_presentationWindowState, hostID = ObjectIdentifier(runtimeHost)] in
                state.withLock { $0.runtimeHostObjectID == hostID ? $0.currentTabID : nil }
            },
            provisionalClaims: [],
            attachmentWorkspaceDirectory: attachmentWorkspaceDirectoryProvider(),
            attachmentRootOverride: sessionAttachmentsRootOverride?(),
            clearConsumedAttachmentsAfterProviderConsumption: clearConsumedAttachmentsAfterProviderConsumption,
            sessionAttachmentLimits: sessionAttachmentLimits,
            modelDisplayNamesByKey: displayNames
        )
    }

    func w25_pushWorkspaceInputs() {
        w25_syncPresentationWindowState()
        let inputs = w25_captureWorkspaceInputs()
        Task { [runtimeHost] in
            await runtimeHost.w25_updateWorkspaceInputs(inputs)
        }
    }

    private func w25_handleWorktreeGateChanged(tabID: UUID) {
        requestUIRefresh(tabID: tabID, urgent: true)
        syncComposerUIState(tabID: tabID)
    }

    private func w25_handleWorktreeLocationRequested(tabID: UUID) -> AgentSessionWorktreeRuntime.OversightLocationSnapshot? {
        agentSessionLinkLocationProjection(forTabID: tabID).map(
            AgentSessionWorktreeRuntime.OversightLocationSnapshot.init
        )
    }

    private func w25_handleWorktreeBindingsChanged(
        _ change: AgentSessionWorktreeRuntime.WorktreeBindingsChange,
        previous: AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    ) {
        if let sessionID = change.sessionID {
            updateWorktreeBindingSummariesInIndex(
                sessionID: sessionID,
                summaries: change.bindingSummaries
            )
        }
        syncSidebarUIState(refresh: true, reason: .metadataUpdated)
        ui.statusPills.update(makeStatusPillsSnapshot())
        requestUIRefresh(tabID: change.tabID, urgent: true)
        notifyAgentSessionLinkLocationChange(forTabID: change.tabID, from: previous?.projection)
    }

    private func w25_handleDerivedStateRefreshed(tabID: UUID) {
        guard currentTabID == tabID else { return }
        syncTranscriptUIState()
    }

    private func w25_handlePrepareForkDestination(
        workspaceID: UUID,
        sourceTabID: UUID,
        cutoff: UUID,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?
    ) async throws -> AgentSessionAdministrationRuntime.ForkReceipt {
        guard workspaceManager?.activeWorkspaceID == workspaceID else {
            throw SessionAdminHostError.sessionUnavailable
        }
        var receipt: AgentSessionAdministrationRuntime.ForkReceipt?
        _ = try await prepareHandoffToNewTab(
            upToItemID: cutoff,
            destinationAgent: destinationAgent,
            destinationModelRaw: destinationModelRaw,
            destinationReasoningEffortRaw: destinationReasoningEffortRaw,
            sourceTabID: sourceTabID,
            activateDestination: false,
            inheritOversightLinks: false,
            missingImagePolicy: .strict,
            isStillAuthorized: { [weak self] in
                await self?.workspaceManager?.activeWorkspaceID == workspaceID
            },
            onConfiguredDestination: { receipt = .init(identity: $0) }
        )
        guard let receipt else {
            throw SessionAdminHostError.invalid("The fork did not acknowledge its configured durable destination. Inspect the created tab before retrying.")
        }
        return receipt
    }

    final class W25WeakViewModelBox: @unchecked Sendable {
        weak var value: AgentModeViewModel?
        init(_ value: AgentModeViewModel) {
            self.value = value
        }
    }

    private static func w25_captureInitialThreadPresentationInput(
        _ box: W25WeakViewModelBox,
        _ tabID: UUID
    ) -> W25InitialThreadPresentationInput? {
        guard let vm = box.value, let promptManager = vm.promptManager else { return nil }
        let isActiveTab = tabID == vm.currentTabID
        if isActiveTab {
            vm.workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let tabState = vm.workspaceManager?.composeTab(with: tabID)
        let promptText = isActiveTab ? promptManager.promptText : tabState?.promptText
        let selection = tabState?.selection ?? StoredSelection()
        return W25InitialThreadPresentationInput(selection: selection, promptText: promptText)
    }

    private static func w25_applyRestorationNotice(_ box: W25WeakViewModelBox, _ tabID: UUID, _ notice: AgentSessionRestorationRecoveryNotice?) {
        box.value?.restorationRecoveryNoticeDidChange(for: tabID, notice: notice)
    }

    private static func w25_applyWorktreeGate(_ box: W25WeakViewModelBox, _ tabID: UUID) {
        box.value?.w25_handleWorktreeGateChanged(tabID: tabID)
    }

    private static func w25_readWorktreeLocation(_ box: W25WeakViewModelBox, _ tabID: UUID) -> AgentSessionWorktreeRuntime.OversightLocationSnapshot? {
        box.value?.w25_handleWorktreeLocationRequested(tabID: tabID)
    }

    private static func w25_applyWorktreeBindings(
        _ box: W25WeakViewModelBox,
        _ change: AgentSessionWorktreeRuntime.WorktreeBindingsChange,
        _ previous: AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    ) {
        box.value?.w25_handleWorktreeBindingsChanged(change, previous: previous)
    }

    private static func w25_applyWorktreeRecovery(_ box: W25WeakViewModelBox) {
        box.value?.syncAllActiveUIState()
    }

    private static func w25_applyPersistenceCommit(_ box: W25WeakViewModelBox, _ tabID: UUID, _ receipt: AgentSessionSaveRuntime.Receipt, _ count: Int) {
        box.value?.publishSessionSave(tabID: tabID, receipt: receipt, canonicalItemCount: count)
    }

    private static func w25_applyRequestUIRefresh(_ box: W25WeakViewModelBox, _ tabID: UUID, _ urgent: Bool) {
        box.value?.requestUIRefresh(tabID: tabID, urgent: urgent)
    }

    private static func w25_applyDerivedStateRefreshed(_ box: W25WeakViewModelBox, _ tabID: UUID) {
        box.value?.w25_handleDerivedStateRefreshed(tabID: tabID)
    }

    private static func w25_applyOracleAvailability(_ box: W25WeakViewModelBox, _ owner: OracleBackgroundInvocationRegistry.Owner) {
        box.value?.refreshOracleBackgroundCancelTarget(owner: owner)
    }

    private static func w25_applySidebarWriters(_ box: W25WeakViewModelBox, _ changedIDs: Set<UUID>) {
        box.value?.refreshSidebarWriters(changedIDs)
    }

    private static func w25_prepareForkDestination(
        _ box: W25WeakViewModelBox,
        workspaceID: UUID,
        sourceTabID: UUID,
        cutoff: UUID,
        destinationAgent: AgentProviderKind,
        destinationModelRaw: String,
        destinationReasoningEffortRaw: String?
    ) async throws -> AgentSessionAdministrationRuntime.ForkReceipt {
        guard let viewModel = box.value else { throw SessionAdminHostError.sessionUnavailable }
        return try await viewModel.w25_handlePrepareForkDestination(
            workspaceID: workspaceID,
            sourceTabID: sourceTabID,
            cutoff: cutoff,
            destinationAgent: destinationAgent,
            destinationModelRaw: destinationModelRaw,
            destinationReasoningEffortRaw: destinationReasoningEffortRaw
        )
    }

    private static func w25_captureVisualWorkspace(
        _ box: W25WeakViewModelBox,
        workspaceID: UUID
    ) -> AgentSessionRuntimeHost.W25VisualWorkspaceSnapshot? {
        box.value?.captureVisualWorkspaceSnapshot(workspaceID: workspaceID)
    }

    private static func w25_ensureSessionBoundToTab(
        _ box: W25WeakViewModelBox,
        session: AgentTabSession,
        membership: AgentSessionRuntimeStore.Membership,
        workspaceID: UUID
    ) async -> AgentSessionPersistenceRuntime.Admission? {
        guard let viewModel = box.value, viewModel.workspaceManager?.activeWorkspaceID == workspaceID else { return nil }
        let result = await viewModel.w25_installPersistentSessionBinding(
            sessionID: nil, tabID: session.tabID, explicitSession: session, expectedMembership: membership,
            mutationTarget: .compareAndSet(workspaceID: workspaceID), invalidateAsyncWork: true,
            freshCreationWorkspaceID: workspaceID
        )
        guard let binding = result.binding, let creation = result.creationHandle else { return nil }
        return .init(sessionID: binding.sessionID, creation: creation)
    }

    private func w25_refreshSessionPresentation(from host: AgentSessionRuntimeHost?, tabID: UUID? = nil) {
        guard runtimeHost === host else { return }
        if let tabID {
            w25_applySessionSnapshotChange(tabID: tabID)
        } else {
            w25_applyAllTabSessionSnapshots()
        }
    }

    func w25_makeHostPresentationCallbacks(for host: AgentSessionRuntimeHost) -> W25HostPresentationCallbacks {
        let box = W25WeakViewModelBox(self)
        return W25HostPresentationCallbacks(
            onSessionsChanged: { [weak host] in
                await box.value?.w25_refreshSessionPresentation(from: host)
            },
            onSessionChanged: { [weak host] tabID in
                await box.value?.w25_refreshSessionPresentation(from: host, tabID: tabID)
            },
            onInitialThreadPresentationInput: { tabID in
                await Self.w25_captureInitialThreadPresentationInput(box, tabID)
            },
            onRestorationNoticeChanged: { tabID, notice in
                await Self.w25_applyRestorationNotice(box, tabID, notice)
            },
            onWorktreeGateChanged: { tabID in
                await Self.w25_applyWorktreeGate(box, tabID)
            },
            onWorktreeLocationRequested: { tabID in
                await Self.w25_readWorktreeLocation(box, tabID)
            },
            onWorktreeBindingsChanged: { change, previous in
                await Self.w25_applyWorktreeBindings(box, change, previous)
            },
            onWorktreeRecoveryChanged: {
                await Self.w25_applyWorktreeRecovery(box)
            },
            onPersistenceCommit: { tabID, receipt, count in
                await Self.w25_applyPersistenceCommit(box, tabID, receipt, count)
            },
            onRequestUIRefresh: { tabID, urgent in
                await Self.w25_applyRequestUIRefresh(box, tabID, urgent)
            },
            onDerivedStateRefreshed: { tabID in
                await Self.w25_applyDerivedStateRefreshed(box, tabID)
            },
            onOracleAvailabilityChanged: { owner in
                await Self.w25_applyOracleAvailability(box, owner)
            },
            onSidebarWritersChanged: { changedIDs in
                await Self.w25_applySidebarWriters(box, changedIDs)
            },
            onPrepareForkDestination: { workspaceID, sourceTabID, cutoff, destinationAgent, destinationModelRaw, destinationReasoningEffortRaw, isStillAuthorized in
                guard await isStillAuthorized() else { throw SessionAdminHostError.sessionUnavailable }
                return try await Self.w25_prepareForkDestination(
                    box,
                    workspaceID: workspaceID,
                    sourceTabID: sourceTabID,
                    cutoff: cutoff,
                    destinationAgent: destinationAgent,
                    destinationModelRaw: destinationModelRaw,
                    destinationReasoningEffortRaw: destinationReasoningEffortRaw
                )
            },
            onCaptureVisualWorkspace: { workspaceID in
                await Self.w25_captureVisualWorkspace(box, workspaceID: workspaceID)
            },
            onEnsureSessionBoundToTab: { session, membership, workspaceID in
                await Self.w25_ensureSessionBoundToTab(box, session: session, membership: membership, workspaceID: workspaceID)
            }
        )
    }

    func w25_bootstrapRuntimeHostComposition(
        useBootstrapPlaceholderLinks: Bool,
        usesSharedSkillCatalog: Bool = true
    ) async {
        let inputs = w25_captureWorkspaceInputs()
        let host = runtimeHost
        let callbacks = w25_makeHostPresentationCallbacks(for: host)
        let snapshot = await host.w25_installInitialComposition(
            windowID: windowID,
            inputs: inputs,
            skillCatalog: w25_injectedSkillCatalog,
            usesSharedSkillCatalog: usesSharedSkillCatalog,
            applyEditsApprovalStore: applyEditsApprovalStore,
            catalogDiagnosticsSink: catalogDiagnosticsSink,
            perfRecorder: perfRecorder,
            mcpServerEnabler: mcpServerEnabler,
            connectionPolicyInstaller: connectionPolicyInstaller,
            shouldManageCodexTooling: shouldManageCodexTooling,
            useBootstrapPlaceholderLinks: useBootstrapPlaceholderLinks,
            callbacks: callbacks,
            runRouteBindings: mcpServer?.runRouteBindings,
            staleSubmitMessage: Self.staleComposerSubmitTargetMessage,
            startLegacyRun: nil
        )
        guard runtimeHost === host else { return }
        w25_applyBootstrapSnapshot(snapshot)
    }

    // MARK: - Main-Actor Listener & Restoration Presentation Stores

    /// Main-actor listener-token registry owned by `AgentModeViewModel`.
    @MainActor
    final class MainActorListenerRegistry {
        private var removals: [W25MainAction] = []

        func addToken(_ token: UUID?, remover: @escaping W25TokenRemover) {
            guard let token else { return }
            removals.append { remover(token) }
        }

        func removeAll() {
            for removal in removals {
                removal()
            }
            removals.removeAll()
        }
    }
}
