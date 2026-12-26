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
    func w25TabID(for session: TabSession) -> UUID? {
        if let tabID = w25_tabID(for: session) {
            if sessions[tabID] === session { return tabID }
            return sessions.first(where: { $0.value === session })?.key
        }
        return nil
    }

    func loadingTranscriptPresentationSnapshot(tabID: UUID?, revision: Int) -> AgentTranscriptPresentationSnapshot {
        AgentTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: revision,
            bindingsHydrated: false
        )
    }

    func publishLoadingTranscriptPresentation(tabID: UUID?) {
        let currentSnapshot = activeTranscriptPresentation
        let isDuplicateLoadingSnapshot = currentSnapshot.tabID == tabID
            && !currentSnapshot.bindingsHydrated
            && currentSnapshot.visibleBlocks.isEmpty
            && currentSnapshot.workingBlocks.isEmpty
            && currentSnapshot.visibleRows.isEmpty
            && currentSnapshot.workingRows.isEmpty
            && currentSnapshot.archivedHistoryState == .empty
        // A loading frame is no scope's committed projection (§4.1).
        let hadContentScope = activeTranscriptPresentationScope != nil
        activeTranscriptPresentationScope = nil
        guard !isDuplicateLoadingSnapshot else {
            if hadContentScope, !isActiveUISyncSuppressed {
                syncTranscriptUIState()
            }
            return
        }

        activeTranscriptPresentation = loadingTranscriptPresentationSnapshot(
            tabID: tabID,
            revision: currentSnapshot.revision &+ 1
        )
    }

    var allowsHeadlessActiveTranscriptBindingPublication: Bool {
        #if DEBUG
            if test_currentTabIDOverride != nil {
                return false
            }
        #endif
        return promptManager == nil
    }

    /// The actor may have removed or replaced the session while a refresh was in flight.
    func cacheCurrentBindings(_ snapshot: AgentW25SessionBindingsSnapshot) -> Bool {
        guard snapshot.isInstalledInScope, isCurrentSession(snapshot.statusPillsSnapshot) else { return false }
        ui.statusPills.cacheBindingsSnapshot(snapshot)
        return true
    }

    func w25CanPresentDerivedTranscript(
        for snapshot: AgentW25SessionBindingsSnapshot,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        let runtimeAllows = requiringLoadedPersistedState
            ? snapshot.canSynchronizeDerivedTranscript
            : snapshot.canSynchronizeDerivedTranscriptUnloaded
        guard runtimeAllows else { return false }
        if let binding = snapshot.persistentSessionBindingIdentity,
           let workspaceManager,
           workspaceManager.activeAgentSessionID(forTabID: snapshot.tabID) != binding.sessionID
        { return false }
        return true
    }

    func w25CanBuildOrPublishActiveTranscriptBindings(for snapshot: AgentW25SessionBindingsSnapshot) -> Bool {
        guard w25CanPresentDerivedTranscript(for: snapshot) else { return false }
        if currentTabID == snapshot.tabID {
            return true
        }
        guard allowsHeadlessActiveTranscriptBindingPublication else {
            return false
        }
        return activeTranscriptPresentation.tabID == nil
            || activeTranscriptPresentation.tabID == snapshot.tabID
    }

    /// Presentation eligibility is separate from runtime transcript materialization. A sidebar
    /// that has moved to another saved conversation must not display this writer's old rows.
    /// The loaded-state exception is reserved for cancelled local source-drift projection (§4.3).
    func canPresentDerivedTranscript(
        for session: TabSession,
        requiringLoadedPersistedState: Bool = true
    ) -> Bool {
        guard let tabID = w25TabID(for: session) else { return false }
        if let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session)
        {
            return w25CanPresentDerivedTranscript(
                for: cached,
                requiringLoadedPersistedState: requiringLoadedPersistedState
            )
        }
        guard let facts = w25TranscriptFacts(for: tabID, session: session) else { return false }
        if requiringLoadedPersistedState, !facts.hasLoadedPersistedState { return false }
        guard !facts.bindingTransitionInProgress else { return false }
        if let binding = facts.persistentSessionBindingIdentity,
           let workspaceManager,
           workspaceManager.activeAgentSessionID(forTabID: tabID) != binding.sessionID
        { return false }
        return true
    }

    /// Shared ownership predicate for work that may build or publish active transcript bindings.
    ///
    /// A session is active-owned when it is the current tab for this view model/window.
    /// Headless/test harness contexts without a prompt manager may also keep publishing the
    /// already-owned transcript presentation, preserving the existing publication fallback.
    func canBuildOrPublishActiveTranscriptBindings(for session: TabSession) -> Bool {
        guard canPresentDerivedTranscript(for: session),
              let tabID = w25TabID(for: session)
        else { return false }
        if currentTabID == tabID {
            return true
        }
        guard allowsHeadlessActiveTranscriptBindingPublication else {
            return false
        }
        return activeTranscriptPresentation.tabID == nil
            || activeTranscriptPresentation.tabID == tabID
    }

    @discardableResult
    func publishTranscriptPresentation(
        from snapshot: AgentW25SessionBindingsSnapshot,
        forceRevision: Bool = false
    ) -> Bool {
        guard cacheCurrentBindings(snapshot) else { return false }
        let currentSnapshot = activeTranscriptPresentation
        let candidateSnapshot = AgentTranscriptPresentationSnapshot(
            tabID: snapshot.transcriptPresentation.tabID,
            revision: currentSnapshot.revision,
            visibleBlocks: snapshot.transcriptPresentation.visibleBlocks,
            workingBlocks: snapshot.transcriptPresentation.workingBlocks,
            visibleRows: snapshot.transcriptPresentation.visibleRows,
            workingRows: snapshot.transcriptPresentation.workingRows,
            rowAnchorIndex: snapshot.transcriptPresentation.rowAnchorIndex,
            anchorBlockIndex: snapshot.transcriptPresentation.anchorBlockIndex,
            archivedHistoryState: snapshot.transcriptPresentation.archivedHistoryState,
            isCompressedHistoryRevealed: snapshot.transcriptPresentation.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: snapshot.transcriptPresentation.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: snapshot.transcriptPresentation.isWindowCappedWhileActive,
            bindingsHydrated: snapshot.transcriptPresentation.bindingsHydrated,
            hydratedPersistentBinding: snapshot.transcriptPresentation.hydratedPersistentBinding,
            hydratedBindingTransitionGeneration: snapshot.transcriptPresentation.hydratedBindingTransitionGeneration,
            performanceSnapshot: snapshot.transcriptPresentation.performanceSnapshot,
            metadata: snapshot.transcriptPresentation.metadata,
            rawToolResultPayloadRenderRevisionByItemID: snapshot.transcriptPresentation.rawToolResultPayloadRenderRevisionByItemID
        )
        let contentChanged = !candidateSnapshot.contentEqualsExcludingPerformance(currentSnapshot)
        #if DEBUG || EDIT_FLOW_PERF
            let performanceChanged = candidateSnapshot.performanceSnapshot != currentSnapshot.performanceSnapshot
        #else
            let performanceChanged = false
        #endif
        #if DEBUG
            if AgentTranscriptDebugInstrumentation.isEnabled {
                let candidateRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(candidateSnapshot.visibleRows)
                let currentRowSemanticDigest = AgentTranscriptDebugInstrumentation.itemSemanticSignature(currentSnapshot.visibleRows)
                let candidateRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(candidateSnapshot.visibleRows)
                let currentRowIdentityDigest = AgentTranscriptDebugInstrumentation.itemIdentitySignature(currentSnapshot.visibleRows)
                let candidateBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(candidateSnapshot.visibleBlocks)
                let currentBlockSemanticDigest = AgentTranscriptDebugInstrumentation.blockSemanticSignature(currentSnapshot.visibleBlocks)
                let candidateBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(candidateSnapshot.visibleBlocks)
                let currentBlockIdentityDigest = AgentTranscriptDebugInstrumentation.blockIdentitySignature(currentSnapshot.visibleBlocks)
                let candidateSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowSemanticDigest,
                    candidateBlockSemanticDigest,
                    "archived=\(String(describing: candidateSnapshot.archivedHistoryState))",
                    "revealed=\(candidateSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(candidateSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(candidateSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: candidateSnapshot.metadata))"
                ])
                let currentSemanticDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowSemanticDigest,
                    currentBlockSemanticDigest,
                    "archived=\(String(describing: currentSnapshot.archivedHistoryState))",
                    "revealed=\(currentSnapshot.isCompressedHistoryRevealed)",
                    "capped=\(currentSnapshot.isWindowCappedWhileActive)",
                    "hydrated=\(currentSnapshot.bindingsHydrated)",
                    "metadata=\(String(describing: currentSnapshot.metadata))"
                ])
                let candidateIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    candidateRowIdentityDigest,
                    candidateBlockIdentityDigest,
                    candidateSemanticDigest
                ])
                let currentIdentityDigest = AgentTranscriptDebugInstrumentation.stableDigest([
                    currentRowIdentityDigest,
                    currentBlockIdentityDigest,
                    currentSemanticDigest
                ])
                AgentTranscriptDebugInstrumentation.emitPresentationPublish(.init(
                    visibleRowCount: candidateSnapshot.visibleRows.count,
                    workingRowCount: candidateSnapshot.workingRows.count,
                    visibleBlockCount: candidateSnapshot.visibleBlocks.count,
                    workingBlockCount: candidateSnapshot.workingBlocks.count,
                    contentChanged: contentChanged,
                    performanceChanged: performanceChanged,
                    forceRevision: forceRevision,
                    willAssignSnapshot: contentChanged || performanceChanged || forceRevision,
                    willIncrementRevision: contentChanged || forceRevision,
                    semanticDigest: candidateSemanticDigest,
                    previousSemanticDigest: currentSemanticDigest,
                    identityDigest: candidateIdentityDigest,
                    previousIdentityDigest: currentIdentityDigest,
                    rowSemanticDigest: candidateRowSemanticDigest,
                    previousRowSemanticDigest: currentRowSemanticDigest,
                    rowIdentityDigest: candidateRowIdentityDigest,
                    previousRowIdentityDigest: currentRowIdentityDigest,
                    blockSemanticDigest: candidateBlockSemanticDigest,
                    previousBlockSemanticDigest: currentBlockSemanticDigest,
                    blockIdentityDigest: candidateBlockIdentityDigest,
                    previousBlockIdentityDigest: currentBlockIdentityDigest,
                    semanticNoOpPublishOpportunity: !contentChanged && (performanceChanged || forceRevision),
                    rowIdentityDrift: candidateRowSemanticDigest == currentRowSemanticDigest && candidateRowIdentityDigest != currentRowIdentityDigest,
                    blockIdentityDrift: candidateBlockSemanticDigest == currentBlockSemanticDigest && candidateBlockIdentityDigest != currentBlockIdentityDigest
                ))
            }
        #endif
        let nextScope = snapshot.isInstalledInScope
            ? transcriptPresentationScope(for: snapshot.transcriptFacts)
            : nil
        guard contentChanged || performanceChanged || forceRevision else {
            if activeTranscriptPresentationScope != nextScope {
                activeTranscriptPresentationScope = nextScope
                if !isActiveUISyncSuppressed { syncTranscriptUIState() }
            }
            return false
        }
        var performanceSnapshot = candidateSnapshot.performanceSnapshot
        #if DEBUG || EDIT_FLOW_PERF
            if contentChanged {
                performanceSnapshot.projectionPublishCount += 1
                let host = runtimeHost
                let tabID = snapshot.tabID
                Task { await host.w25IncrementProjectionPublishCount(tabID: tabID) }
            }
        #endif
        let nextRevision = (contentChanged || forceRevision)
            ? currentSnapshot.revision &+ 1
            : currentSnapshot.revision
        activeTranscriptPresentationScope = nextScope
        activeTranscriptPresentation = AgentTranscriptPresentationSnapshot(
            tabID: candidateSnapshot.tabID,
            revision: nextRevision,
            visibleBlocks: candidateSnapshot.visibleBlocks,
            workingBlocks: candidateSnapshot.workingBlocks,
            visibleRows: candidateSnapshot.visibleRows,
            workingRows: candidateSnapshot.workingRows,
            rowAnchorIndex: candidateSnapshot.rowAnchorIndex,
            anchorBlockIndex: candidateSnapshot.anchorBlockIndex,
            archivedHistoryState: candidateSnapshot.archivedHistoryState,
            isCompressedHistoryRevealed: candidateSnapshot.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: candidateSnapshot.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: candidateSnapshot.isWindowCappedWhileActive,
            bindingsHydrated: candidateSnapshot.bindingsHydrated,
            hydratedPersistentBinding: candidateSnapshot.hydratedPersistentBinding,
            hydratedBindingTransitionGeneration: candidateSnapshot.hydratedBindingTransitionGeneration,
            performanceSnapshot: performanceSnapshot,
            metadata: candidateSnapshot.metadata,
            rawToolResultPayloadRenderRevisionByItemID: candidateSnapshot.rawToolResultPayloadRenderRevisionByItemID
        )
        if !isActiveUISyncSuppressed {
            let isSameTabActiveStreamFlush = snapshot.runState.isActive
                && snapshot.tabID == currentSnapshot.tabID
                && !forceRevision
            let now = ProcessInfo.processInfo.systemUptime
            if !isSameTabActiveStreamFlush || (now - lastStreamingRuntimeMetricsSyncUptime) >= 0.25 {
                syncRuntimeMetricsUIState()
            }
            syncRunInteractionUIState()
        }
        return contentChanged
    }

    @discardableResult
    func publishTranscriptPresentation(from session: TabSession, forceRevision: Bool = false) -> Bool {
        let host = runtimeHost
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let publishedImmediately: Bool
        if let tabID = w25TabID(for: session),
           let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session)
        {
            publishedImmediately = publishTranscriptPresentation(from: cached, forceRevision: forceRevision)
        } else {
            publishedImmediately = false
        }
        Task { [weak self] in
            let fresh = await host.w25BuildBindingsSnapshot(
                for: session,
                revision: revision,
                restorationStore: restorationStore
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            _ = publishTranscriptPresentation(from: fresh, forceRevision: forceRevision && !publishedImmediately)
        }
        return publishedImmediately
    }

    #if DEBUG
        @discardableResult
        func test_publishTranscriptPresentation(tabID: UUID, forceRevision: Bool = false) -> Bool {
            guard let session = sessions[tabID] else { return false }
            return publishTranscriptPresentation(from: session, forceRevision: forceRevision)
        }

        func test_publishLoadingTranscriptPresentation(tabID: UUID?) {
            publishLoadingTranscriptPresentation(tabID: tabID)
        }
    #endif

    func setActiveTranscriptBindingsHydrated(_ value: Bool) {
        if !value {
            if let tabID = activeTranscriptPresentation.tabID {
                let host = runtimeHost
                Task { await host.w25ClearCurrentBindingHydration(tabID: tabID) }
            }
            publishLoadingTranscriptPresentation(tabID: activeTranscriptPresentation.tabID)
            return
        }
        let snapshot = activeTranscriptPresentation
        guard let tabID = snapshot.tabID, sessions[tabID] != nil else {
            return
        }
        if let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.hasLoadedPersistedState,
           !cached.bindingTransitionInProgress
        {
            let hydratedBinding = cached.persistentSessionBindingIdentity
            let hydratedTransitionGeneration = cached.bindingTransitionGeneration
            if !snapshot.bindingsHydrated
                || snapshot.hydratedPersistentBinding != hydratedBinding
                || snapshot.hydratedBindingTransitionGeneration != hydratedTransitionGeneration
            {
                activeTranscriptPresentation = .init(
                    tabID: snapshot.tabID,
                    revision: snapshot.revision,
                    visibleBlocks: snapshot.visibleBlocks,
                    workingBlocks: snapshot.workingBlocks,
                    visibleRows: snapshot.visibleRows,
                    workingRows: snapshot.workingRows,
                    rowAnchorIndex: snapshot.rowAnchorIndex,
                    anchorBlockIndex: snapshot.anchorBlockIndex,
                    archivedHistoryState: snapshot.archivedHistoryState,
                    isCompressedHistoryRevealed: snapshot.isCompressedHistoryRevealed,
                    isTranscriptWindowExpanded: snapshot.isTranscriptWindowExpanded,
                    isWindowCappedWhileActive: snapshot.isWindowCappedWhileActive,
                    bindingsHydrated: true,
                    hydratedPersistentBinding: hydratedBinding,
                    hydratedBindingTransitionGeneration: hydratedTransitionGeneration,
                    performanceSnapshot: snapshot.performanceSnapshot,
                    metadata: snapshot.metadata,
                    rawToolResultPayloadRenderRevisionByItemID: snapshot.rawToolResultPayloadRenderRevisionByItemID
                )
            }
        }
        let host = runtimeHost
        Task { @AgentSessionActor [weak self] in
            guard let result = await host.w25MarkCurrentBindingHydrated(tabID: tabID) else { return }
            await self?.applyHydratedTranscriptBinding(
                host: host,
                tabID: result.tabID,
                hydratedPersistentBinding: result.hydratedPersistentBinding,
                hydratedBindingTransitionGeneration: result.hydratedBindingTransitionGeneration
            )
        }
    }

    private func applyHydratedTranscriptBinding(
        host: AgentSessionRuntimeHost,
        tabID: UUID,
        hydratedPersistentBinding: AgentPersistentSessionBindingIdentity?,
        hydratedBindingTransitionGeneration: UInt64?
    ) {
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        let current = activeTranscriptPresentation
        guard current.tabID == tabID else { return }
        guard !current.bindingsHydrated
            || current.hydratedPersistentBinding != hydratedPersistentBinding
            || current.hydratedBindingTransitionGeneration != hydratedBindingTransitionGeneration
        else { return }
        activeTranscriptPresentation = .init(
            tabID: current.tabID,
            revision: current.revision,
            visibleBlocks: current.visibleBlocks,
            workingBlocks: current.workingBlocks,
            visibleRows: current.visibleRows,
            workingRows: current.workingRows,
            rowAnchorIndex: current.rowAnchorIndex,
            anchorBlockIndex: current.anchorBlockIndex,
            archivedHistoryState: current.archivedHistoryState,
            isCompressedHistoryRevealed: current.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: current.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: current.isWindowCappedWhileActive,
            bindingsHydrated: true,
            hydratedPersistentBinding: hydratedPersistentBinding,
            hydratedBindingTransitionGeneration: hydratedBindingTransitionGeneration,
            performanceSnapshot: current.performanceSnapshot,
            metadata: current.metadata,
            rawToolResultPayloadRenderRevisionByItemID: current.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    func setCompressedHistoryVisibility(tabID: UUID, isRevealed: Bool) {
        guard sessions[tabID] != nil else { return }
        Task { [weak self] in await self?.setCompressedHistoryVisibilityAsync(tabID: tabID, isRevealed: isRevealed) }
    }

    func setCompressedHistoryVisibilityAsync(tabID: UUID, isRevealed: Bool) async {
        guard sessions[tabID] != nil else { return }
        let host = runtimeHost
        guard let snapshot = await host.w25SetCompressedHistoryVisibility(
            tabID: tabID, isRevealed: isRevealed, revision: activeTranscriptPresentation.revision, restorationStore: transcriptRestoration
        ), ObjectIdentifier(runtimeHost) == ObjectIdentifier(host),
            w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot)
        else { return }
        _ = publishTranscriptPresentation(from: snapshot)
    }

    func setTranscriptWindowExpanded(tabID: UUID, isExpanded: Bool) {
        guard sessions[tabID] != nil else { return }
        Task { [weak self] in await self?.setTranscriptWindowExpandedAsync(tabID: tabID, isExpanded: isExpanded) }
    }

    func setTranscriptWindowExpandedAsync(tabID: UUID, isExpanded: Bool) async {
        guard sessions[tabID] != nil else { return }
        let host = runtimeHost
        guard let snapshot = await host.w25SetTranscriptWindowExpanded(
            tabID: tabID, isExpanded: isExpanded, revision: activeTranscriptPresentation.revision, restorationStore: transcriptRestoration
        ), ObjectIdentifier(runtimeHost) == ObjectIdentifier(host),
            w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot)
        else { return }
        _ = publishTranscriptPresentation(from: snapshot)
    }

    private func syncActiveTranscriptFollowBindings(
        tabID: UUID,
        armingState: AgentTranscriptAutoFollowArmingState
    ) {
        let nextState = ActiveTranscriptFollowBindingState(tabID: tabID, armingState: armingState)
        guard activeTranscriptFollowBindingState != nextState else { return }
        activeTranscriptFollowBindingState = nextState
    }

    func republishTranscriptPresentationForRunStateChangeIfNeeded(_ session: TabSession) {
        // Run facts are pane status even before the transcript is publishable (§4.4 row 3).
        if let tabID = w25TabID(for: session), tabID == currentTabID {
            syncTranscriptUIState()
        }
        let host = runtimeHost
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let currentTabID = self.currentTabID
        let allowHeadless = allowsHeadlessActiveTranscriptBindingPublication
        let presentationTabID = activeTranscriptPresentation.tabID
        let hasWorkspaceManager = workspaceManager != nil
        let activeSessionIDForTab = w25TabID(for: session).flatMap { workspaceManager?.activeAgentSessionID(forTabID: $0) }
        let screenUpdates = ui.screenUpdates
        screenUpdates.beginAsyncRefresh()
        Task { [weak self] in
            defer { screenUpdates.endAsyncRefresh() }
            let snapshot = await host.w25PrepareUpdateBindingsSnapshot(
                session: session,
                rebuildsTranscript: true,
                currentTabID: currentTabID,
                allowHeadlessFallback: allowHeadless,
                currentPresentationTabID: presentationTabID,
                hasWorkspaceManager: hasWorkspaceManager,
                activeSessionIDForTab: activeSessionIDForTab,
                revision: revision,
                restorationStore: restorationStore,
                includeDebugSummary: false
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            guard cacheCurrentBindings(snapshot) else { return }
            if snapshot.tabID == self.currentTabID, snapshot.isInstalledInScope {
                syncTranscriptUIState()
            }
            guard w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot) else { return }
            if self.currentTabID == snapshot.tabID {
                w25ApplyUpdateBindingsSnapshot(snapshot, rebuildsTranscript: true)
            } else {
                _ = publishTranscriptPresentation(from: snapshot)
            }
        }
    }

    @discardableResult
    func updatePermissionBindingState(
        from snapshot: AgentW25SessionBindingsSnapshot,
        syncUI: Bool = true
    ) -> Bool {
        let externallyManagedReason = AgentProviderControlsProjection.externallyManagedPermissionReason(
            isSubagent: snapshot.usesSubagentPolicy,
            isMCPControlled: snapshot.isMCPControlled,
            permissionProfile: snapshot.permissionProfile
        )
        let nextState = ActivePermissionChromeState(
            permissionProfile: snapshot.permissionProfile,
            isSubagent: snapshot.usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        var didChange = false
        if activePermissionChromeState != nextState {
            activePermissionChromeState = nextState
            didChange = true
        }

        let nextControlsBinding = AgentProviderControlsProjection().controlsBinding(
            selectedAgent: snapshot.selectedAgent,
            selectedModelRaw: snapshot.selectedModelRaw,
            claudeEffortLevel: snapshot.claudeEffortLevel,
            permissionProfile: snapshot.permissionProfile,
            isSubagent: snapshot.usesSubagentPolicy,
            externallyManagedReason: externallyManagedReason
        )
        if activeProviderControlsBinding != nextControlsBinding {
            activeProviderControlsBinding = nextControlsBinding
            didChange = true
        }
        if didChange, syncUI {
            syncComposerUIState(tabID: snapshot.tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        return didChange
    }

    @discardableResult
    func updatePermissionBindingState(from session: TabSession, syncUI: Bool = true) -> Bool {
        if let tabID = w25TabID(for: session),
           let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session)
        {
            return updatePermissionBindingState(from: cached, syncUI: syncUI)
        }
        let host = runtimeHost
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        Task { [weak self] in
            let snapshot = await host.w25BuildBindingsSnapshot(
                for: session,
                revision: revision,
                restorationStore: restorationStore
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            guard cacheCurrentBindings(snapshot) else { return }
            _ = updatePermissionBindingState(from: snapshot, syncUI: syncUI)
        }
        return false
    }

    func w25ApplyBindingsSnapshot(_ snapshot: AgentW25SessionBindingsSnapshot) {
        guard cacheCurrentBindings(snapshot) else { return }
        guard w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot) else {
            if snapshot.tabID == currentTabID, !publishRetainedLocalProjection(for: snapshot) {
                publishLoadingTranscriptPresentation(tabID: snapshot.tabID)
            }
            return
        }
        AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            publishTranscriptPresentation(from: snapshot, forceRevision: false)

            let nextLiveBashExecutionByItemID = snapshot.bashLiveExecutionByTranscriptItemID
            if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
            }
            if runState != snapshot.runState {
                runState = snapshot.runState
            }
            if waitingPrompt != snapshot.uiWaitingPrompt {
                waitingPrompt = snapshot.uiWaitingPrompt
            }
            if runningStatusText != snapshot.runningStatusText {
                runningStatusText = snapshot.runningStatusText
            }
            if activeAgentRunStartedAt != snapshot.activeAgentRunStartedAt {
                activeAgentRunStartedAt = snapshot.activeAgentRunStartedAt
            }
            if pendingAskUser != snapshot.uiPendingAskUser {
                pendingAskUser = snapshot.uiPendingAskUser
            }
            if pendingApproval != snapshot.uiPendingApproval {
                pendingApproval = snapshot.uiPendingApproval
            }
            if pendingPermissionsRequest != snapshot.uiPendingPermissionsRequest {
                pendingPermissionsRequest = snapshot.uiPendingPermissionsRequest
            }
            if pendingMCPElicitationRequest != snapshot.uiPendingMCPElicitationRequest {
                pendingMCPElicitationRequest = snapshot.uiPendingMCPElicitationRequest
            }
            if pendingApplyEditsReview != snapshot.uiPendingApplyEditsReview {
                pendingApplyEditsReview = snapshot.uiPendingApplyEditsReview
            }
            if pendingWorktreeMergeReview != snapshot.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = snapshot.uiPendingWorktreeMergeReview
            }
            if autoEditEnabled != snapshot.autoEditEnabled {
                autoEditEnabled = snapshot.autoEditEnabled
            }
            updatePermissionBindingState(from: snapshot, syncUI: false)
            if contextUsage != snapshot.codexContextUsage {
                contextUsage = snapshot.codexContextUsage
            }
            if contextUsageSnapshot != snapshot.contextUsageSnapshot {
                contextUsageSnapshot = snapshot.contextUsageSnapshot
            }
            syncActiveTranscriptFollowBindings(tabID: snapshot.tabID, armingState: snapshot.followArmingState)
            if pendingFileAttachments != snapshot.pendingFileAttachments {
                pendingFileAttachments = snapshot.pendingFileAttachments
            }
            if pendingTaggedFileAttachments != snapshot.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = snapshot.pendingTaggedFileAttachments
            }
            if selectedAgent != snapshot.selectedAgent {
                selectedAgent = snapshot.selectedAgent
            }
            if selectedModelRaw != snapshot.selectedModelRaw {
                selectedModelRaw = snapshot.selectedModelRaw
            }
            if selectedReasoningEffortRaw != snapshot.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = snapshot.selectedReasoningEffortRaw
            }
            if selectedWorkflow != snapshot.selectedWorkflow {
                selectedWorkflow = snapshot.selectedWorkflow
            }
        }

        updateDynamicModelPolling()
        syncAllActiveUIState(tabID: snapshot.tabID)
    }

    func applySessionToBindings(_ session: TabSession) {
        if let tabID = w25TabID(for: session),
           let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session),
           let mirror = session.liveProjectionMirror(),
           cached.persistentSessionBindingIdentity == mirror.persistentBinding,
           cached.bindingTransitionGeneration == mirror.bindingTransitionGeneration,
           cached.bindingTransitionInProgress == mirror.bindingTransitionInProgress,
           cached.hasLoadedPersistedState == mirror.hasLoadedPersistedState,
           cached.transcriptFacts.qualifiedRestorationReadiness == mirror.restorationReadiness,
           cached.sourceItemsRevision == mirror.sourceItemsRevision,
           // A copy from before the chat finished loading must not take a loaded chat back to loading.
           cached.transcriptPresentation.bindingsHydrated || !isActiveTranscriptPresentationHydrated(for: tabID)
        {
            w25ApplyBindingsSnapshot(cached)
        }
        Task { [weak self] in await self?.applySessionToBindingsAsync(session) }
    }

    func applySessionToBindingsAsync(_ session: TabSession) async {
        let host = runtimeHost
        let currentTabID = self.currentTabID
        let allowHeadless = allowsHeadlessActiveTranscriptBindingPublication
        let presentationTabID = activeTranscriptPresentation.tabID
        let hasWorkspaceManager = workspaceManager != nil
        let activeSessionIDForTab = w25TabID(for: session).flatMap { workspaceManager?.activeAgentSessionID(forTabID: $0) }
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let snapshot = await host.w25PrepareApplySessionToBindings(
            session: session,
            currentTabID: currentTabID,
            allowHeadlessFallback: allowHeadless,
            currentPresentationTabID: presentationTabID,
            hasWorkspaceManager: hasWorkspaceManager,
            activeSessionIDForTab: activeSessionIDForTab,
            revision: revision,
            restorationStore: restorationStore
        )
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        w25ApplyBindingsSnapshot(snapshot)
    }

    func clearBindings() {
        AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
            activeSessionLoadInProgressTabID = nil
            isRestoringState = true
            defer { isRestoringState = false }

            activeTranscriptPresentationScope = nil
            activeTranscriptPresentation = .init(
                revision: activeTranscriptPresentation.revision &+ 1
            )
            activeTranscriptFollowBindingState = .init()
            activeBashLiveExecutionByItemID = [:]
            runState = .idle
            waitingPrompt = nil
            runningStatusText = nil
            activeAgentRunStartedAt = nil
            pendingAskUser = nil
            pendingApproval = nil
            pendingPermissionsRequest = nil
            pendingMCPElicitationRequest = nil
            pendingApplyEditsReview = nil
            pendingWorktreeMergeReview = nil
            autoEditEnabled = ApplyEditsApprovalStore.globalDefaultAutoEditEnabled()
            activePermissionChromeState = .userConfigured
            activeProviderControlsBinding = nil
            contextUsage = nil
            contextUsageSnapshot = nil
            pendingFileAttachments = []
            pendingTaggedFileAttachments = []
            selectedWorkflow = nil
        }
        updateDynamicModelPolling()
        syncAllActiveUIState()
    }

    #if DEBUG
        /// Diagnostic-only helper: record an `AgentModePerfDiagnostics` session snapshot for
        /// every live `TabSession`, or for the subset of tabs in `tabIDs` when provided.
        @discardableResult
        func test_recordPerfSessionSnapshotsForAllTabs(
            source: String,
            tabIDs: Set<UUID>? = nil
        ) -> [UUID] {
            guard perfRecorder.isEnabled else { return [] }
            let recorder = perfRecorder
            let host = runtimeHost
            let recordedTabIDs = Array(sessions.keys.filter { tabIDs?.contains($0) ?? true })
            Task {
                _ = await host.w25RecordPerfSessionSnapshots(
                    source: source,
                    tabIDs: tabIDs,
                    perfRecorder: recorder
                )
            }
            return recordedTabIDs
        }
    #endif

    func requestUIRefresh(
        tabID: UUID,
        urgent: Bool = false,
        scope: UIRefreshScope = .full
    ) {
        #if DEBUG
            if perfRecorder.isEnabled {
                perfRecorder.increment(urgent ? "ui.refresh.request.urgent" : "ui.refresh.request.coalesced", tabID: tabID)
                perfRecorder.increment("ui.refresh.request.scope.\(scope.rawValue)", tabID: tabID)
                perfRecorder.event(
                    "ui.refresh.request",
                    tabID: tabID,
                    fields: [
                        "urgent": String(urgent),
                        "scope": scope.rawValue,
                        "pendingBeforeInsert": String(pendingUIRefreshScopesByTabID.count),
                        "hasScheduledFlush": String(uiRefreshTask != nil)
                    ]
                )
            }
        #endif
        let existingScopes = pendingUIRefreshScopesByTabID[tabID] ?? []
        if scope == .full || existingScopes.contains(.full) {
            pendingUIRefreshScopesByTabID[tabID] = [.full]
            pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        } else {
            pendingUIRefreshScopesByTabID[tabID] = existingScopes.union([scope])
        }
        // Eagerly detect run-state transitions so background-tab sidebar rows
        // get their unseen badge even when the tab isn't the current one and
        // won't go through the active-tab-only `updateBindingsFromSession`.
        if let session = sessions[tabID] {
            observeSidebarRunStateTransition(for: session)
        }
        if urgent {
            uiRefreshTask?.cancel()
            refreshUIAtNextDisplay()
            return
        }
        scheduleUIRefreshFlushIfNeeded()
    }

    func admitAssistantPresentationRefresh(
        request: AssistantPresentationRequest,
        canAdmitRuntime: Bool,
        session: TabSession
    ) {
        guard canAdmitRuntime,
              canAdmitAssistantPresentationRequestOnMain(request, session: session)
        else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedBeforeAdmission", tabID: request.tabID)
            #endif
            return
        }
        pendingAssistantPresentationByTabID[request.tabID] = request
        #if DEBUG
            perfRecorder.increment("ui.assistantPresentation.admitted", tabID: request.tabID)
        #endif
        scheduleUIRefreshFlushIfNeeded()
    }

    func requestAssistantPresentationRefresh(
        session: TabSession,
        sourceItemsRevision: Int,
        flushGeneration: UInt64
    ) {
        let host = runtimeHost
        Task { [weak self] in
            let (request, canAdmitRuntime) = await host.w25MakeAssistantPresentationRequest(
                session: session,
                sourceItemsRevision: sourceItemsRevision,
                flushGeneration: flushGeneration
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            admitAssistantPresentationRefresh(request: request, canAdmitRuntime: canAdmitRuntime, session: session)
        }
    }

    private func canAdmitAssistantPresentationRequestOnMain(
        _ request: AssistantPresentationRequest,
        session: TabSession
    ) -> Bool {
        guard currentTabID == request.tabID,
              sessions[request.tabID] === session,
              ObjectIdentifier(session) == request.sessionIdentity,
              activeSessionLoadInProgressTabID != request.tabID,
              activeTranscriptPresentation.tabID == request.tabID,
              activeTranscriptPresentation.bindingsHydrated,
              activeTranscriptPresentation.hydratedPersistentBinding == request.persistentBinding,
              activeTranscriptPresentation.hydratedBindingTransitionGeneration == request.bindingTransitionGeneration,
              !(pendingUIRefreshScopesByTabID[request.tabID]?.contains(.full) ?? false)
        else {
            return false
        }
        return true
    }

    private func scheduleUIRefreshFlushIfNeeded() {
        guard uiRefreshTask == nil else { return }
        let interval = ui.screenUpdates.streamingInterval
        uiRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.refreshUIAtNextDisplay()
        }
    }

    /// A caller that reads the refreshed values in the same turn calls `flushPendingUIRefresh()` instead.
    private func refreshUIAtNextDisplay() {
        uiRefreshTask = nil
        if ui.screenUpdates.isWindowHidden {
            // An assistant request names an exact revision, which may be gone when the window is shown.
            for tabID in pendingAssistantPresentationByTabID.keys {
                pendingUIRefreshScopesByTabID[tabID] = [.full]
            }
            pendingAssistantPresentationByTabID.removeAll()
        }
        if ui.screenUpdates.hasWindow, let currentTabID, let session = sessions[currentTabID],
           pendingUIRefreshScopesByTabID[currentTabID] != nil
        {
            guard activeTranscriptIdentifies(session) else {
                flushPendingUIRefresh()
                return
            }
            updateBindingsFromSession(session, rebuildsTranscript: false)
        }
        ui.screenUpdates.request(.chat) { [weak self] in self?.flushPendingUIRefresh() }
    }

    /// Links, the window title and presence read which chat this is, so a change of chat can't wait.
    func activeTranscriptIdentifies(_ session: TabSession) -> Bool {
        guard let tabID = w25TabID(for: session),
              activeTranscriptPresentation.tabID == tabID
        else { return false }
        if let cached = ui.statusPills.cachedBindingsSnapshot(for: tabID),
           cached.sessionIdentity == ObjectIdentifier(session)
        {
            return activeTranscriptPresentation.hydratedPersistentBinding == cached.authoritativeHydratedBinding
                && activeTranscriptPresentation.hydratedBindingTransitionGeneration
                == cached.authoritativeHydratedBindingTransitionGeneration
                && w25CanBuildOrPublishActiveTranscriptBindings(for: cached)
        }
        return canBuildOrPublishActiveTranscriptBindings(for: session)
    }

    /// Fetches an immutable value snapshot for the currently visible tab across the session boundary.
    func fetchVisibleTabPresentationSnapshot(for tabID: UUID) async -> AgentVisibleTabPresentationSnapshot? {
        let expectedGeneration = sessionActivationGeneration
        #if DEBUG
            test_visibleTabSnapshotFetchCount &+= 1
            test_visibleTabSnapshotInFlightCount += 1
            test_visibleTabSnapshotMaxInFlightCount = max(
                test_visibleTabSnapshotMaxInFlightCount,
                test_visibleTabSnapshotInFlightCount
            )
            defer { test_visibleTabSnapshotInFlightCount -= 1 }
            if let hook = test_beforeVisibleTabSnapshotFetchCommit {
                await hook()
            }
        #endif
        guard !Task.isCancelled,
              !hasPreparedForWindowClose,
              !hasDetachedClosingPresentation,
              currentTabID == tabID,
              sessionActivationGeneration == expectedGeneration,
              sessions[tabID] != nil
        else { return nil }
        let host = runtimeHost
        let result = await host.w25FetchVisibleTabPresentationSnapshot(
            tabID: tabID,
            expectedGeneration: expectedGeneration,
            currentPresentation: activeTranscriptPresentation,
            owner: currentPaneOwner,
            activeSessionIDForTab: workspaceManager?.activeAgentSessionID(forTabID: tabID),
            isCurrentTab: currentTabID == tabID,
            allowHeadlessFallback: allowsHeadlessActiveTranscriptBindingPublication,
            restorationStore: transcriptRestoration
        )
        guard !Task.isCancelled,
              !hasPreparedForWindowClose,
              !hasDetachedClosingPresentation,
              currentTabID == tabID,
              sessionActivationGeneration == expectedGeneration,
              ObjectIdentifier(runtimeHost) == ObjectIdentifier(host),
              let result
        else { return nil }
        guard cacheCurrentBindings(result.bindings) else { return nil }
        return result.visible
    }

    func applyVisibleTabPresentationSnapshot(_ snapshot: AgentVisibleTabPresentationSnapshot) {
        guard currentTabID == snapshot.tabID,
              sessionActivationGeneration == snapshot.sessionActivationGeneration,
              !hasPreparedForWindowClose,
              !hasDetachedClosingPresentation
        else { return }
        AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
            if activeTranscriptPresentation != snapshot.presentation
                || activeTranscriptPresentationScope != snapshot.presentationScope
            {
                activeTranscriptPresentationScope = snapshot.presentationScope
                activeTranscriptPresentation = snapshot.presentation
            }
            if activeTranscriptFollowBindingState != snapshot.followBindingState {
                activeTranscriptFollowBindingState = snapshot.followBindingState
            }
            if activeBashLiveExecutionByItemID != snapshot.activeBashLiveExecutionByItemID {
                activeBashLiveExecutionByItemID = snapshot.activeBashLiveExecutionByItemID
            }
            if runState != snapshot.runState {
                runState = snapshot.runState
            }
            if runningStatusText != snapshot.runningStatusText {
                runningStatusText = snapshot.runningStatusText
            }
            if activeAgentRunStartedAt != snapshot.activeAgentRunStartedAt {
                activeAgentRunStartedAt = snapshot.activeAgentRunStartedAt
            }
        }
        ui.transcript.updateRestorationRecoveryNotice(snapshot.restorationRecoveryNotice, for: snapshot.tabID)
        syncTranscriptUIState()
        syncRunInteractionUIState()
    }

    /// Schedules at most one in-flight visible-tab snapshot fetch for this window on display refresh.
    /// Hidden windows skip fetching until shown; bursts coalesce into one trailing refresh.
    func requestVisibleTabSnapshotOnDisplayRefresh() {
        guard !ui.screenUpdates.isWindowHidden,
              !hasPreparedForWindowClose,
              !hasDetachedClosingPresentation
        else { return }
        if visibleTabSnapshotFetchTask != nil {
            visibleTabSnapshotFetchNeedsRerun = true
            return
        }
        visibleTabSnapshotFetchNeedsRerun = false
        visibleTabSnapshotFetchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                visibleTabSnapshotFetchTask = nil
                visibleTabSnapshotFetchNeedsRerun = false
            }
            while !Task.isCancelled, !hasPreparedForWindowClose, !hasDetachedClosingPresentation, !ui.screenUpdates.isWindowHidden {
                visibleTabSnapshotFetchNeedsRerun = false
                if let tabID = currentTabID,
                   let snapshot = await fetchVisibleTabPresentationSnapshot(for: tabID)
                {
                    applyVisibleTabPresentationSnapshot(snapshot)
                }
                guard visibleTabSnapshotFetchNeedsRerun else { break }
            }
        }
    }

    func flushPendingUIRefresh() {
        runtimeHost.w25_drainPendingPresentationCallbacks()
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        guard !pendingUIRefreshScopesByTabID.isEmpty || !pendingAssistantPresentationByTabID.isEmpty else {
            #if DEBUG
                perfRecorder.event("ui.refresh.flushSkipped", fields: ["reason": "empty"])
            #endif
            return
        }
        let scopesByTabID = pendingUIRefreshScopesByTabID
        let assistantPresentationRequests = pendingAssistantPresentationByTabID
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()
        #if DEBUG
            perfRecorder.increment("ui.refresh.flush")
            perfRecorder.event(
                "ui.refresh.flushStart",
                fields: ["tabCount": String(scopesByTabID.count)]
            )
        #endif
        var didRequestFullRefresh = false
        for (tabID, scopes) in scopesByTabID {
            guard let session = sessions[tabID] else { continue }
            if scopes.contains(.full) {
                #if DEBUG
                    perfRecorder.increment("ui.refresh.flush.scope.full", tabID: tabID)
                #endif
                didRequestFullRefresh = true
                updateBindingsFromSession(session)
            } else {
                performScopedUIRefresh(tabID: tabID, scopes: scopes)
            }
        }
        // Sidebar revision is already bumped by dedicated publishers (sessions,
        // sessionIndex, sessionListSortDates, sessionListCacheReady, runState,
        // tabsWithActiveAgentRun, mcpControlledTabIDs, sidebar search, visible
        // count, session name updates). Syncing here without `refresh: true`
        // keeps the snapshot fresh without publishing a new revision on every
        // provider event flush.
        if didRequestFullRefresh {
            syncSidebarUIState()
        }
        for (tabID, request) in assistantPresentationRequests {
            guard let session = sessions[tabID] else { continue }
            performAssistantPresentationRefresh(session: session, request: request)
        }
        #if DEBUG
            if let diagnosticsStartMS {
                perfRecorder.event(
                    "ui.refresh.flushComplete",
                    fields: [
                        "tabCount": String(scopesByTabID.count),
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS)
                    ]
                )
            }
        #endif
    }

    func removePendingUIRefresh(for tabID: UUID) {
        pendingUIRefreshScopesByTabID.removeValue(forKey: tabID)
        pendingAssistantPresentationByTabID.removeValue(forKey: tabID)
        guard pendingUIRefreshScopesByTabID.isEmpty, pendingAssistantPresentationByTabID.isEmpty else { return }
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
    }

    private func performAssistantPresentationRefresh(
        session: TabSession,
        request: AssistantPresentationRequest
    ) {
        guard canAdmitAssistantPresentationRequestOnMain(request, session: session) else {
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.rejectedAtFlush", tabID: request.tabID)
            #endif
            return
        }
        let host = runtimeHost
        let currentTabID = self.currentTabID
        let allowHeadless = allowsHeadlessActiveTranscriptBindingPublication
        let presentationTabID = activeTranscriptPresentation.tabID
        let hasWorkspaceManager = workspaceManager != nil
        let activeSessionIDForTab = workspaceManager?.activeAgentSessionID(forTabID: request.tabID)
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let screenUpdates = ui.screenUpdates
        screenUpdates.beginAsyncRefresh()
        Task { [weak self] in
            defer { screenUpdates.endAsyncRefresh() }
            let outcome = await host.w25PerformAssistantPresentationRefresh(
                tabID: request.tabID,
                request: request,
                currentTabID: currentTabID,
                allowHeadlessFallback: allowHeadless,
                currentPresentationTabID: presentationTabID,
                hasWorkspaceManager: hasWorkspaceManager,
                activeSessionIDForTab: activeSessionIDForTab,
                revision: revision,
                restorationStore: restorationStore
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            guard outcome.admitted,
                  let snapshot = outcome.snapshot,
                  canAdmitAssistantPresentationRequestOnMain(request, session: session)
            else {
                #if DEBUG
                    perfRecorder.increment("ui.assistantPresentation.rejectedAfterCatchUp", tabID: request.tabID)
                #endif
                return
            }
            AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
                _ = publishTranscriptPresentation(from: snapshot)
            }
            syncTranscriptUIState()
            #if DEBUG
                perfRecorder.increment("ui.assistantPresentation.published", tabID: request.tabID)
            #endif
        }
    }

    private func performScopedUIRefresh(
        tabID: UUID,
        scopes: Set<UIRefreshScope>
    ) {
        guard tabID == currentTabID else {
            #if DEBUG
                perfRecorder.event(
                    "ui.refresh.scopedSkipped",
                    tabID: tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID),
                        "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                    ]
                )
            #endif
            return
        }
        let host = runtimeHost
        let allowHeadless = allowsHeadlessActiveTranscriptBindingPublication
        let presentationTabID = activeTranscriptPresentation.tabID
        let hasWorkspaceManager = workspaceManager != nil
        let activeSessionIDForTab = workspaceManager?.activeAgentSessionID(forTabID: tabID)
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let screenUpdates = ui.screenUpdates
        screenUpdates.beginAsyncRefresh()
        Task { [weak self] in
            defer { screenUpdates.endAsyncRefresh() }
            guard let result = await host.w25PerformScopedUIRefresh(
                tabID: tabID,
                scopes: scopes,
                currentTabID: tabID,
                allowHeadlessFallback: allowHeadless,
                currentPresentationTabID: presentationTabID,
                hasWorkspaceManager: hasWorkspaceManager,
                activeSessionIDForTab: activeSessionIDForTab,
                revision: revision,
                restorationStore: restorationStore
            ),
                let self,
                ObjectIdentifier(runtimeHost) == ObjectIdentifier(host),
                currentTabID == tabID
            else { return }
            guard cacheCurrentBindings(result.bindingsSnapshot) else { return }
            if result.includesTranscriptRuntime {
                #if DEBUG
                    perfRecorder.increment("ui.refresh.flush.scope.transcriptRuntime", tabID: tabID)
                #endif
                if w25CanBuildOrPublishActiveTranscriptBindings(for: result.bindingsSnapshot) {
                    AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
                        _ = publishTranscriptPresentation(from: result.bindingsSnapshot)
                    }
                }
                if let nextLiveBash = result.bashLiveExecutionByItemID,
                   activeBashLiveExecutionByItemID != nextLiveBash
                {
                    activeBashLiveExecutionByItemID = nextLiveBash
                } else {
                    syncTranscriptUIState()
                }
            }
            if result.includesRuntimeMetrics {
                #if DEBUG
                    perfRecorder.increment("ui.refresh.flush.scope.runtimeMetrics", tabID: tabID)
                #endif
                let didChangeUsage = contextUsage != result.codexContextUsage
                let didChangeSnapshot = contextUsageSnapshot != result.contextUsageSnapshot
                if didChangeSnapshot {
                    contextUsageSnapshot = result.contextUsageSnapshot
                }
                if didChangeUsage {
                    contextUsage = result.codexContextUsage
                } else if didChangeSnapshot {
                    syncRuntimeMetricsUIState()
                }
            }
            #if DEBUG
                perfRecorder.event(
                    "ui.refresh.scopedComplete",
                    tabID: tabID,
                    fields: [
                        "scopes": scopes.map(\.rawValue).sorted().joined(separator: ",")
                    ]
                )
            #endif
        }
    }

    func w25ApplyUpdateBindingsSnapshot(
        _ snapshot: AgentW25SessionBindingsSnapshot,
        rebuildsTranscript: Bool = true
    ) {
        guard cacheCurrentBindings(snapshot) else { return }
        let tabID = snapshot.tabID
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
        #endif
        observeSidebarRunStateTransition(tabID: tabID, runState: snapshot.runState)
        guard tabID == currentTabID else {
            #if DEBUG
                perfRecorder.increment("ui.updateBindings.skippedInactive", tabID: tabID)
                perfRecorder.event(
                    "ui.updateBindings.skipped",
                    tabID: tabID,
                    fields: [
                        "reason": "inactiveTab",
                        "currentTabID": perfRecorder.shortID(currentTabID)
                    ]
                )
            #endif
            return
        }
        guard w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot) else {
            if !publishRetainedLocalProjection(for: snapshot) {
                publishLoadingTranscriptPresentation(tabID: tabID)
            }
            return
        }

        var invalidation: ActiveUIInvalidation = []
        var shouldRefreshSidebarForRunState = false
        let previousTranscriptPresentation = activeTranscriptPresentation
        let previousTranscriptSnapshot = ui.transcript.snapshot
        let previousRunInteractionSnapshot = ui.runInteraction.snapshot

        if ui.composer.props.currentTabID != tabID {
            invalidation.insert(.composer)
        }
        if ui.statusPills.snapshot.currentTabID != tabID {
            invalidation.insert(.statusPills)
        }
        if previousTranscriptSnapshot.currentTabID != tabID {
            invalidation.insert(.transcript)
        }
        if previousRunInteractionSnapshot.currentTabID != tabID {
            invalidation.insert(.runInteraction)
        }

        AgentSessionPresentationRuntime.withMainActorUISyncSuppressed {
            isRestoringState = true
            defer { isRestoringState = false }

            if rebuildsTranscript {
                publishTranscriptPresentation(from: snapshot)
                if activeTranscriptPresentation != previousTranscriptPresentation {
                    invalidation.formUnion([.transcript, .runtimeMetrics, .runInteraction])
                }
                let nextLiveBashExecutionByItemID = snapshot.bashLiveExecutionByTranscriptItemID
                if activeBashLiveExecutionByItemID != nextLiveBashExecutionByItemID {
                    activeBashLiveExecutionByItemID = nextLiveBashExecutionByItemID
                    invalidation.insert(.transcript)
                }
                if previousTranscriptSnapshot.runtimeFooterByItemID != snapshot.runtimeFootersByItemID {
                    invalidation.insert(.transcript)
                }
                let previousFollowBindingState = activeTranscriptFollowBindingState
                syncActiveTranscriptFollowBindings(tabID: tabID, armingState: snapshot.followArmingState)
                if activeTranscriptFollowBindingState != previousFollowBindingState {
                    invalidation.insert(.transcript)
                }
            }
            if runState != snapshot.runState {
                runState = snapshot.runState
                invalidation.formUnion([.composer, .statusPills, .runInteraction])
                shouldRefreshSidebarForRunState = true
            }
            if waitingPrompt != snapshot.uiWaitingPrompt {
                waitingPrompt = snapshot.uiWaitingPrompt
                invalidation.formUnion([.composer, .runInteraction])
            }
            if runningStatusText != snapshot.runningStatusText {
                runningStatusText = snapshot.runningStatusText
                invalidation.insert(.runInteraction)
            }
            if activeAgentRunStartedAt != snapshot.activeAgentRunStartedAt {
                activeAgentRunStartedAt = snapshot.activeAgentRunStartedAt
                invalidation.insert(.runInteraction)
            }
            if pendingAskUser != snapshot.uiPendingAskUser {
                pendingAskUser = snapshot.uiPendingAskUser
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.pendingUserInputRequest != snapshot.uiPendingUserInputRequest {
                invalidation.insert(.runInteraction)
            }
            if pendingApproval != snapshot.uiPendingApproval {
                pendingApproval = snapshot.uiPendingApproval
                invalidation.insert(.runInteraction)
            }
            if pendingPermissionsRequest != snapshot.uiPendingPermissionsRequest {
                pendingPermissionsRequest = snapshot.uiPendingPermissionsRequest
                invalidation.insert(.runInteraction)
            }
            if pendingApplyEditsReview != snapshot.uiPendingApplyEditsReview {
                pendingApplyEditsReview = snapshot.uiPendingApplyEditsReview
                invalidation.insert(.runInteraction)
            }
            if pendingWorktreeMergeReview != snapshot.uiPendingWorktreeMergeReview {
                pendingWorktreeMergeReview = snapshot.uiPendingWorktreeMergeReview
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.activeRunID != snapshot.runID {
                invalidation.insert(.runInteraction)
            }
            if previousRunInteractionSnapshot.latestUserSequenceIndex != snapshot.latestUserSequenceIndex {
                invalidation.insert(.runInteraction)
            }
            if autoEditEnabled != snapshot.autoEditEnabled {
                autoEditEnabled = snapshot.autoEditEnabled
                invalidation.formUnion([.composer, .statusPills])
            }
            if updatePermissionBindingState(from: snapshot, syncUI: false) {
                invalidation.formUnion([.composer, .statusPills])
            }
            if contextUsage != snapshot.codexContextUsage {
                contextUsage = snapshot.codexContextUsage
                invalidation.insert(.runtimeMetrics)
            }
            if contextUsageSnapshot != snapshot.contextUsageSnapshot {
                contextUsageSnapshot = snapshot.contextUsageSnapshot
                invalidation.insert(.runtimeMetrics)
            }
            if pendingFileAttachments != snapshot.pendingFileAttachments {
                pendingFileAttachments = snapshot.pendingFileAttachments
                invalidation.insert(.composer)
            }
            if pendingTaggedFileAttachments != snapshot.pendingTaggedFileAttachments {
                pendingTaggedFileAttachments = snapshot.pendingTaggedFileAttachments
                invalidation.insert(.composer)
            }
            if selectedAgent != snapshot.selectedAgent {
                selectedAgent = snapshot.selectedAgent
                invalidation.formUnion([.composer, .statusPills, .runtimeMetrics, .runInteraction])
            }
            if selectedModelRaw != snapshot.selectedModelRaw {
                selectedModelRaw = snapshot.selectedModelRaw
                invalidation.formUnion([.composer, .runtimeMetrics, .runInteraction])
            }
            if selectedReasoningEffortRaw != snapshot.selectedReasoningEffortRaw {
                selectedReasoningEffortRaw = snapshot.selectedReasoningEffortRaw
                invalidation.formUnion([.composer, .runInteraction])
            }
            if selectedWorkflow != snapshot.selectedWorkflow {
                selectedWorkflow = snapshot.selectedWorkflow
                invalidation.insert(.statusPills)
            }
        }
        if shouldRefreshSidebarForRunState {
            syncSidebarUIState(refresh: true, reason: .runState)
        }
        let runtimeSnapshot = ui.runtimeMetrics.runtimeVM.snapshot
        let analyticsSnapshot = snapshot.transcriptAnalyticsSnapshot
        if runtimeSnapshot.estimatedTranscriptTokens != analyticsSnapshot.estimatedTranscriptTokens
            || runtimeSnapshot.observedReadFileCount != analyticsSnapshot.observedReadFiles.count
            || runtimeSnapshot.selectedAgent != snapshot.selectedAgent
            || runtimeSnapshot.selectedModelRaw != snapshot.selectedModelRaw
            || runtimeSnapshot.claudeWakePressure != snapshot.claudeWakePressure
        {
            invalidation.insert(.runtimeMetrics)
        }
        if contextUsage == nil,
           analyticsSnapshot.latestWorkspaceContextItem != nil
           || analyticsSnapshot.latestManageSelectionItem != nil,
           runtimeSnapshot.usageSource == .unavailable
        {
            invalidation.insert(.runtimeMetrics)
        }
        if !invalidation.contains(.statusPills),
           ui.statusPills.snapshot.codexWindow != (selectedAgent == .codexExec ? AgentCodexWindowProps(snapshot: snapshot.statusPillsSnapshot) : nil)
        {
            invalidation.insert(.statusPills)
        }
        if !invalidation.contains(.composer), ui.composer.props != makeComposerProps(tabID: tabID) {
            invalidation.insert(.composer)
        }
        if invalidation.isEmpty {
            #if DEBUG
                perfRecorder.event("ui.updateBindings.noUISync", tabID: tabID)
            #endif
        } else {
            syncActiveUIState(tabID: tabID, invalidation: invalidation)
        }
        #if DEBUG
            if let diagnosticsStartMS, let summary = snapshot.debugSummary {
                perfRecorder.event(
                    "ui.updateBindings.complete",
                    tabID: tabID,
                    fields: [
                        "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                        "runState": String(describing: snapshot.runState),
                        "items": String(summary.itemsCount),
                        "workingRows": String(summary.workingRowsCount),
                        "visibleRows": String(summary.visibleRowsCount),
                        "pendingApproval": String(summary.hasPendingApproval),
                        "liveBash": String(summary.liveBashCount),
                        "runtimeFooters": String(summary.runtimeFootersCount),
                        "syncComposer": String(invalidation.contains(.composer)),
                        "syncStatus": String(invalidation.contains(.statusPills)),
                        "syncRuntime": String(invalidation.contains(.runtimeMetrics)),
                        "syncTranscript": String(invalidation.contains(.transcript)),
                        "syncRun": String(invalidation.contains(.runInteraction))
                    ]
                )
            }
        #endif
        if let summary = snapshot.debugSummary {
            Self.logCodexDebug("[AgentModeVM][Transcript] updateBindings tab=\(tabID) runState=\(snapshot.runState) sourceItems=\(summary.itemsCount) workingRows=\(summary.workingRowsCount) visibleRows=\(summary.visibleRowsCount) archivedHidden=\(summary.archivedHidden) pendingApproval=\(summary.hasPendingApproval)")
            Self.logCodexDebug(
                "[AgentModeVM][TranscriptOrder] updateBindings tab=\(tabID) sourceTail=\(summary.sourceTailDebug) workingRowTail=\(summary.workingRowTailDebug) workingBlockTail=\(summary.workingBlockTailDebug)"
            )
        }
    }

    private func prepareUpdateBindingsForActiveTab(
        _ session: TabSession,
        triggerProviderSwitchCheck: Bool = true
    ) -> UUID? {
        if triggerProviderSwitchCheck {
            providerSwitchPreviewDidChange(session)
        }
        let resolvedTabID = w25TabID(for: session)
        #if DEBUG
            test_updateBindingsCallCount += 1
            if let resolvedTabID {
                perfRecorder.increment("ui.updateBindings.called", tabID: resolvedTabID)
            }
        #endif
        // Run-state transition observation runs before the inactive-tab guard
        // so background sessions still raise sidebar attention badges when
        // providers call updateBindings directly (e.g. draft attachments).
        observeSidebarRunStateTransition(for: session)
        guard let tabID = resolvedTabID, tabID == currentTabID else {
            #if DEBUG
                if let resolvedTabID {
                    perfRecorder.increment("ui.updateBindings.skippedInactive", tabID: resolvedTabID)
                    perfRecorder.event(
                        "ui.updateBindings.skipped",
                        tabID: resolvedTabID,
                        fields: [
                            "reason": "inactiveTab",
                            "currentTabID": perfRecorder.shortID(currentTabID)
                        ]
                    )
                }
            #endif
            return nil
        }
        return tabID
    }

    /// Code outside the views also reads these copies, for example a new chat takes its model from
    /// them. `rebuildsTranscript: false` updates them at once while the costly transcript waits.
    func updateBindingsFromSession(_ session: TabSession, rebuildsTranscript: Bool = true) {
        guard let tabID = prepareUpdateBindingsForActiveTab(session) else { return }
        let screenUpdates = ui.screenUpdates
        screenUpdates.beginAsyncRefresh()
        Task { [weak self] in
            defer { screenUpdates.endAsyncRefresh() }
            await self?.applyAsyncUpdateBindingsFromSession(
                session,
                tabID: tabID,
                rebuildsTranscript: rebuildsTranscript
            )
        }
    }

    func updateBindingsFromSessionAsync(_ session: TabSession, rebuildsTranscript: Bool = true) async {
        await providerSwitchPreviewDidChangeAsync(session)
        guard let tabID = prepareUpdateBindingsForActiveTab(session, triggerProviderSwitchCheck: false) else { return }
        await applyAsyncUpdateBindingsFromSession(
            session,
            tabID: tabID,
            rebuildsTranscript: rebuildsTranscript
        )
    }

    private func applyAsyncUpdateBindingsFromSession(
        _ session: TabSession,
        tabID: UUID,
        rebuildsTranscript: Bool
    ) async {
        guard tabID == currentTabID else { return }
        let host = runtimeHost
        let allowHeadless = allowsHeadlessActiveTranscriptBindingPublication
        let presentationTabID = activeTranscriptPresentation.tabID
        let hasWorkspaceManager = workspaceManager != nil
        let activeSessionIDForTab = workspaceManager?.activeAgentSessionID(forTabID: tabID)
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        #if DEBUG
            let includeDebugSummary = perfRecorder.isEnabled
            let recorder = perfRecorder
        #else
            let includeDebugSummary = false
        #endif
        let snapshot = await host.w25PrepareUpdateBindingsSnapshot(
            session: session,
            rebuildsTranscript: rebuildsTranscript,
            currentTabID: tabID,
            allowHeadlessFallback: allowHeadless,
            currentPresentationTabID: presentationTabID,
            hasWorkspaceManager: hasWorkspaceManager,
            activeSessionIDForTab: activeSessionIDForTab,
            revision: revision,
            restorationStore: restorationStore,
            includeDebugSummary: includeDebugSummary
        )
        #if DEBUG
            if includeDebugSummary {
                _ = await host.w25RecordPerfSessionSnapshots(
                    source: "updateBindings",
                    tabIDs: [snapshot.tabID],
                    perfRecorder: recorder
                )
            }
        #endif
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        w25ApplyUpdateBindingsSnapshot(snapshot, rebuildsTranscript: rebuildsTranscript)
    }

    func selectWorkflow(_ workflow: AgentWorkflowDefinition?, tabID requested: UUID? = nil) {
        guard let tabID = requested ?? currentTabID else { return }
        let isCurrentTab = tabID == currentTabID
        if isCurrentTab {
            selectedWorkflow = workflow
        } else if sessions[tabID] == nil {
            return
        }
        let host = runtimeHost
        Task { [weak self] in
            if isCurrentTab {
                _ = await self?.session(for: tabID)
            }
            let outcome = await host.w25SelectWorkflow(
                workflow,
                tabID: tabID,
                isCurrentTab: isCurrentTab
            )
            guard outcome.applied, let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            if let statusPills = outcome.statusPills {
                guard isCurrentSession(statusPills) else { return }
                ui.statusPills.cacheSessionSnapshot(statusPills, for: tabID)
            }
            if tabID == currentTabID {
                selectedWorkflow = workflow
                syncComposerUIState(tabID: tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
            if let session = outcome.session {
                await providerSwitchPreviewDidChangeAsync(session)
            }
        }
    }

    func normalizeTranscriptFollowStateForViewActivation(tabID: UUID?) {
        guard let tabID, sessions[tabID] != nil else { return }
        guard tabID == currentTabID || promptManager == nil else { return }
        if tabID == currentTabID {
            syncActiveTranscriptFollowBindings(tabID: tabID, armingState: .armed)
        }
        let host = runtimeHost
        Task { _ = await host.w25SetTranscriptAutoFollowArmingState(.armed, tabID: tabID) }
    }

    func setTranscriptAutoFollowArmingState(
        tabID: UUID,
        state: AgentTranscriptAutoFollowArmingState
    ) {
        if tabID == currentTabID {
            syncActiveTranscriptFollowBindings(tabID: tabID, armingState: state)
        }
        let host = runtimeHost
        Task { [weak self] in
            _ = await self?.session(for: tabID)
            _ = await host.w25SetTranscriptAutoFollowArmingState(state, tabID: tabID)
        }
    }

    func refreshDerivedTranscriptState(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason = .manualRefresh,
        publishActivePresentation: Bool = true
    ) {
        Task { [weak self] in
            await self?.refreshDerivedTranscriptStateAsync(
                for: session,
                reason: reason,
                publishActivePresentation: publishActivePresentation
            )
        }
    }

    func refreshDerivedTranscriptStateAsync(
        for session: TabSession,
        reason: DerivedTranscriptRefreshReason = .manualRefresh,
        publishActivePresentation: Bool = true
    ) async {
        let host = runtimeHost
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        let snapshot = await host.w25RefreshDerivedTranscriptState(
            session: session,
            reason: reason,
            revision: revision,
            restorationStore: restorationStore
        )
        guard ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
        guard cacheCurrentBindings(snapshot) else { return }
        if publishActivePresentation {
            publishDerivedTranscriptSnapshot(snapshot)
        }
    }

    func publishDerivedTranscriptState(for session: TabSession) {
        let host = runtimeHost
        let revision = activeTranscriptPresentation.revision
        let restorationStore = transcriptRestoration
        Task { [weak self] in
            let snapshot = await host.w25BuildBindingsSnapshot(
                for: session,
                revision: revision,
                restorationStore: restorationStore
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            publishDerivedTranscriptSnapshot(snapshot)
        }
    }

    private func publishDerivedTranscriptSnapshot(_ snapshot: AgentW25SessionBindingsSnapshot) {
        if w25CanBuildOrPublishActiveTranscriptBindings(for: snapshot) {
            let publishSignpost = EditFlowPerf.begin(
                EditFlowPerf.Stage.Transcript.publish,
                EditFlowPerf.Dimensions(lineCount: snapshot.transcriptCanonicalVisibleRowCount)
            )
            _ = publishTranscriptPresentation(from: snapshot)
            EditFlowPerf.end(
                EditFlowPerf.Stage.Transcript.publish,
                publishSignpost,
                EditFlowPerf.Dimensions(lineCount: snapshot.transcriptCanonicalVisibleRowCount)
            )
        } else {
            // Retained cancelled-drift scope: publish this already-built local projection (§4.3).
            publishRetainedLocalProjection(for: snapshot)
        }
    }

    #if DEBUG
        /// W0 paired harness access to the existing live-refresh commit, not a new owner.
        func test_applyQuietW0ScalePresentation(_ presentation: BuiltTranscriptPresentation, to session: TabSession) {
            let host = runtimeHost
            Task {
                await host.w25ApplyQuietW0ScalePresentation(presentation, to: session)
            }
        }
    #endif

    func resolvedSessionDisplayName(for tabID: UUID) -> String {
        normalizedSessionTitle(workspaceManager?.composeTabName(with: tabID))
    }

    func codexThreadDisplayName(for tabID: UUID) -> String {
        let composeName = workspaceManager?.composeTabName(with: tabID)
        if let composeName,
           !composeName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return AgentSession.validatedName(composeName)
        }
        if let sessionID = boundSessionID(for: tabID),
           let entry = ownerValidatedSessionIndex[sessionID]
        {
            return AgentSession.validatedName(entry.name)
        }
        return AgentSession.validatedName(normalizedSessionTitle(composeName))
    }

    func normalizedSessionTitle(_ raw: String?) -> String {
        AgentSessionRestoreSupport.normalizedSessionTitle(raw)
    }

    func upsertSessionIndex(
        sessionID: UUID,
        tabID: UUID,
        name: String,
        lastUserMessageAt: Date?,
        savedAt: Date,
        lastRunStateRaw: String?,
        itemCount: Int,
        agentKindRaw: String?,
        agentModelRaw: String?,
        agentReasoningEffortRaw: String?,
        acpModelParameterSelections: [ACPModelParameterSelection] = [],
        autoEditEnabled: Bool,
        autoWakeOnOversightUpdates: Bool = false,
        agentSessionLinkAutoWakeTargetSessionIDs: Set<UUID> = [],
        routineWakeIntervalEnabled: Bool = false,
        routineWakeIntervalSeconds: Int = AgentSessionLinkRoutineWakeInterval.defaultSeconds,
        periodicIdleWakeEnabled: Bool = false,
        periodicIdleWakeIntervalSeconds: Int = AgentSessionLinkPeriodicWakeInterval.defaultSeconds,
        parentSessionID: UUID? = nil,
        createdByOverseerSessionID: UUID? = nil,
        organizationalParentID: UUID? = nil,
        delegationScopeID: UUID? = nil,
        hasUnknownConversationContent: Bool = false,
        isMCPOriginated: Bool = false,
        worktreeBindingSummaries: [AgentSessionWorktreeBindingSummary] = [],
        activeWorktreeMergeSummaries: [AgentSessionWorktreeMergeSummary] = [],
        originWorkflowID: String? = nil,
        originWorkflowDisplayName: String? = nil,
        lastRunStartedAt: Date? = nil
    ) {
        applyLocalSessionIndexUpsert(AgentSessionIndexEntry(
            id: sessionID,
            tabID: tabID,
            name: name,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: savedAt,
            lastRunStateRaw: lastRunStateRaw,
            itemCount: itemCount,
            agentKindRaw: agentKindRaw,
            agentModelRaw: agentModelRaw,
            agentReasoningEffortRaw: agentReasoningEffortRaw,
            acpModelParameterSelections: acpModelParameterSelections,
            autoEditEnabled: autoEditEnabled,
            autoWakeOnOversightUpdates: autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: AgentSessionLinkRoutineWakeInterval.normalized(routineWakeIntervalSeconds),
            periodicIdleWakeEnabled: periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: AgentSessionLinkPeriodicWakeInterval.normalized(periodicIdleWakeIntervalSeconds),
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID,
            hasUnknownConversationContent: hasUnknownConversationContent,
            isMCPOriginated: isMCPOriginated,
            worktreeBindingSummaries: worktreeBindingSummaries,
            activeWorktreeMergeSummaries: activeWorktreeMergeSummaries,
            originWorkflowID: originWorkflowID,
            originWorkflowDisplayName: originWorkflowDisplayName,
            lastRunStartedAt: lastRunStartedAt
        ))
    }

    func cleanupLegacyMCPRunRoutingIfPresent(
        boundSessionID _: UUID?,
        liveSession _: TabSession?,
        explicitRunID _: UUID? = nil,
        reason _: String
    ) async {
        // All routes are independent; originating controllers and bootstrap rollback own cleanup receipts.
    }

    func removeSessionIndex(sessionID: UUID) {
        applyLocalSessionIndexRemoval(sessionID: sessionID)
    }

    func removeSessionIndex(forTabID tabID: UUID) {
        let ids = ownerValidatedSessionIndex.values.filter { $0.tabID == tabID }.map(\.id)
        for id in ids {
            applyLocalSessionIndexRemoval(sessionID: id)
        }
    }

    var ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry] {
        sessionIndexStore.ownerValidatedSessionIndex
    }

    var ownerValidatedSessionListSortDates: [UUID: Date] {
        sessionIndexStore.ownerValidatedSessionListSortDates
    }

    var ownerValidatedSessionListCacheReady: Bool {
        sessionIndexStore.ownerValidatedSessionListCacheReady
    }

    var ownerValidatedSidebarRestoreBaseline: AgentSidebarRestoreBaseline? {
        sessionIndexStore.ownerValidatedSidebarRestoreBaseline
    }

    /// Sidebar rows need the current index owner. Execution host readiness gates the transcript.
    var isSidebarOwnerPending: Bool {
        if case .awaitingOwner = sessionIndexPresentationOwner() {
            true
        } else {
            false
        }
    }

    /// Positional restoration inputs every sidebar cache and fingerprint keys on (§5.6).
    var sidebarRestorePresentationKey: SidebarRestorePresentationKey {
        let baseline = ownerValidatedSidebarRestoreBaseline
        return SidebarRestorePresentationKey(
            baselineOwner: baseline?.owner,
            baselineRevision: baseline?.revision,
            isOwnerPending: isSidebarOwnerPending
        )
    }

    func cancelSessionIndexRefresh() {
        if let token = activeSessionIndexRefreshToken,
           sessionIndexStore.isOwnerCurrent(token.owner)
        {
            publishSessionIndexReplacement(activeSessionIndexRefreshBaselineEntries, token: token)
        }
        sessionListCacheTask?.cancel()
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
    }

    func installSessionIndexOwner(
        _ owner: SessionIndexOwner,
        workspace: WorkspaceModel?
    ) {
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        cancelSessionIndexRefresh()
        peerIndexObservation = nil
        pendingPeerBindings.removeAll()
        if owner.workspaceID != nil {
            let host = runtimeHost
            let task = Task { [weak self] in
                let stream = await host.w25ObserveIndexCommits()
                for await (identity, entry) in stream {
                    guard !Task.isCancelled, let self else { break }
                    await receivePeerIndexEntry(entry, from: identity, owner: owner)
                }
            }
            peerIndexObservation = AnyCancellable {
                task.cancel()
            }
        }
        sessionIndexStore.installOwner(owner, workspace: workspace)
        lastSidebarContentFingerprint = nil
        #if DEBUG
            if let baseline = sessionIndexStore.sidebarRestoreBaseline, baseline.owner == owner {
                restorePerfRecorder.event(
                    "sidebarRestore.baselineCaptured",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(owner.workspaceID),
                        "activationEpoch": "\(owner.activationEpoch)",
                        "revision": "\(baseline.revision)",
                        "coveredTabs": "\(baseline.entries.count)"
                    ]
                )
            }
        #endif
    }

    private func receivePeerIndexEntry(
        _ entry: AgentSessionIndexEntry,
        from identity: AgentSessionRuntimeStore.WriterIdentity,
        owner: SessionIndexOwner
    ) async {
        guard identity.workspaceID == owner.workspaceID,
              !hasDetachedClosingPresentation, !hasPreparedForWindowClose,
              sessionIndexStore.isOwnerCurrent(owner),
              let manager = workspaceManager, manager.activeWorkspaceID == owner.workspaceID,
              !sessionIndexStore.sessionIndexLocalRemovals.contains(entry.id),
              ownerValidatedSessionIndex[entry.id].map({ $0.tabID == entry.tabID }) != false
        else { return }
        let host = runtimeHost
        guard await host.w25CanAcceptPeerIndexEntry(sessionID: entry.id, identity: identity) else { return }
        guard !hasDetachedClosingPresentation, !hasPreparedForWindowClose,
              sessionIndexStore.isOwnerCurrent(owner),
              workspaceManager === manager, manager.activeWorkspaceID == owner.workspaceID,
              !sessionIndexStore.sessionIndexLocalRemovals.contains(entry.id),
              ownerValidatedSessionIndex[entry.id].map({ $0.tabID == entry.tabID }) != false
        else { return }
        pendingPeerBindings[entry.tabID] = nil
        let carriers = manager.sessionCarriers(sessionIDs: [entry.id], tabIDs: [entry.tabID])
        guard carriers.count <= 1 else { return }
        if let carrier = carriers.first {
            guard carrier.workspaceID == owner.workspaceID, carrier.tab.id == entry.tabID else { return }
            if carrier.tab.activeAgentSessionID == nil, entry.parentSessionID != nil {
                // A new carrier may be absent, but an existing empty tab must first confirm its
                // binding. Keep only its latest receipt and wait for the indexed publication.
                pendingPeerBindings[entry.tabID] = manager.$workspaces.dropFirst().map { _ in () }
                    .receive(on: DispatchQueue.main)
                    .filter { [weak manager] in
                        guard let tab = manager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab else { return true }
                        return tab.activeAgentSessionID != nil
                    }
                    .prefix(1).sink { [weak self] in
                        guard let self, sessionIndexStore.isOwnerCurrent(owner) else { return }
                        pendingPeerBindings[entry.tabID] = nil
                        guard workspaceManager?.uniqueSessionCarrier(tabID: entry.tabID)?.tab.activeAgentSessionID == entry.id else { return }
                        Task { [weak self] in
                            await self?.receivePeerIndexEntry(entry, from: identity, owner: owner)
                        }
                    }
                return
            }
            guard carrier.tab.activeAgentSessionID == entry.id else { return }
        }
        guard sessions[entry.tabID] == nil else { return }
        sessionIndexStore.applyLocalUpsert(entry)
    }

    func publishSessionIndexReplacement(
        _ base: [UUID: AgentSessionIndexEntry],
        token: SessionIndexRefreshToken
    ) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        let replacement = sessionIndexStore.sessionIndexEntriesApplyingLocalOverlay(to: base)
        sessionIndexStore.setSessionIndexAndRebuildSortDates(replacement)
    }

    func applyLocalSessionIndexUpsert(_ entry: AgentSessionIndexEntry) {
        sessionIndexStore.applyLocalUpsert(entry)
    }

    private func applyLocalSessionIndexRemoval(sessionID: UUID) {
        sessionIndexStore.applyLocalRemoval(sessionID: sessionID)
    }

    func currentWorkspaceSnapshot(for owner: SessionIndexOwner) -> WorkspaceModel? {
        if let workspace = workspaceManager?.activeWorkspace,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        if let workspace = lastKnownWorkspaceSnapshot,
           workspace.id == owner.workspaceID
        {
            return workspace
        }
        return nil
    }
}
