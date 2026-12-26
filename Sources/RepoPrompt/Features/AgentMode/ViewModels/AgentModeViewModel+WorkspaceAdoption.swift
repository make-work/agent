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

@MainActor
extension AgentModeViewModel {
    @MainActor
    final class WorkspaceHostBinding {
        private nonisolated let hostLock: OSAllocatedUnfairLock<AgentSessionRuntimeHost>

        fileprivate(set) var host: AgentSessionRuntimeHost {
            didSet {
                let updated = host
                hostLock.withLock { $0 = updated }
            }
        }

        nonisolated var currentHost: AgentSessionRuntimeHost {
            hostLock.withLock { $0 }
        }

        init(_ host: AgentSessionRuntimeHost) {
            self.host = host
            hostLock = OSAllocatedUnfairLock(initialState: host)
        }
    }

    // MARK: - Workspace Handling

    private func w25_orderedTabs(for workspace: WorkspaceModel) -> [(tabID: UUID, sessionID: UUID, isActiveTab: Bool)] {
        var orderedTabs: [(tabID: UUID, sessionID: UUID, isActiveTab: Bool)] = []
        if let activeTabID = workspace.activeComposeTabID,
           let activeSessionID = workspace.composeTabs.first(where: { $0.id == activeTabID })?.activeAgentSessionID
        {
            orderedTabs.append((activeTabID, activeSessionID, true))
        }
        for tab in workspace.composeTabs where tab.id != workspace.activeComposeTabID {
            if let sessionID = tab.activeAgentSessionID {
                orderedTabs.append((tab.id, sessionID, false))
            }
        }
        return orderedTabs
    }

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?) async {
        let preservesDrafts = refusedWorkspaceActivationOwner?.workspaceID == workspace?.id && workspace != nil
        let owner = sessionIndexStore.receiveWorkspaceSwitchNotification(workspace)
        await handleWorkspaceSwitch(workspace, owner: owner, preservesDrafts: preservesDrafts)
    }

    func handleWorkspaceSwitch(_ workspace: WorkspaceModel?, owner: SessionIndexOwner, preservesDrafts: Bool = false) async {
        await Self.performingWorkspaceAdoptionFor.withValue(ObjectIdentifier(self)) {
            await performWorkspaceAdoption(workspace, owner: owner, preservesDrafts: preservesDrafts)
        }
    }

    func performWorkspaceAdoption(
        _ workspace: WorkspaceModel?,
        owner: SessionIndexOwner,
        preservesDrafts: Bool = false
    ) async {
        // A refused or superseded adoption must wake only its own waiters.
        defer {
            finishDestructiveWorkspaceAdoption(owner)
            if let adoption = workspaceAdoption, adoption.owner == owner, adoption.result == nil {
                adoption.refuse()
                if refusedWorkspaceActivationOwner == owner, !hasPreparedForWindowClose, !hasDetachedClosingPresentation {
                    activeSessionLoadInProgressTabID = nil
                    if !isActiveUISyncSuppressed { syncComposerUIState() }
                }
            }
            clearQueuedWorkspaceSwitchOwner(owner)
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 1)
        guard sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) else { return }
        beginDestructiveWorkspaceAdoption(owner)
        ui.sessionSidebar.invalidateSelectionForWorkspaceChange()
        sessionSidebarArchivedVisibleSessionCount = Self.sessionSidebarArchivedPageSize
        ui.sharedSession.detach()
        lastKnownWorkspaceSnapshot = workspace
        installSessionIndexOwner(owner, workspace: workspace)
        clearQueuedWorkspaceSwitchOwner(owner)
        w25_pushWorkspaceInputs()
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 2)
        guard sessionIndexStore.isOwnerCurrent(owner) else { return }
        // One discovery level per activation that actually takes ownership. Opened *after* the
        // ownership guard, and before any suspension point, so an activation that bails without a
        // successor cannot leave a level open that nothing will ever settle — restoration would
        // wait on this window forever. Every exit below either completes this level (this
        // activation is still the owner) or leaves it to the successor that superseded it; a stale
        // owner can never settle a level it does not own.
        let discoveryEpoch = beginAgentSessionLinkDiscoveryEpoch(workspaceID: workspace?.id)
        // Synchronous: only schedules the delayed, low-priority sweep for this workspace's storage.
        scheduleSessionAttachmentSweepIfNeeded(for: workspace)
        #if DEBUG
            let workspaceSwitchStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let workspaceSwitchInitialSessions = sessions.count
            let workspaceSwitchInitialActiveTabID = workspace?.activeComposeTabID
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.begin",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "hasWorkspace": "\(workspace != nil)",
                    "sessionsBefore": "\(workspaceSwitchInitialSessions)",
                    "activeTabID": restorePerfRecorder.shortID(workspaceSwitchInitialActiveTabID)
                ]
            )
        #endif
        let initialActiveTabID = workspace?.activeComposeTabID
        workspaceSwitchInFlight = workspace != nil
        activeSessionLoadInProgressTabID = initialActiveTabID
        if workspace != nil {
            publishLoadingTranscriptPresentation(tabID: initialActiveTabID)
            if !isActiveUISyncSuppressed,
               isAgentModeActive || canonicalWorkspaceHostPreparation != nil || refusedWorkspaceActivationOwner != nil
            {
                syncComposerUIState(tabID: initialActiveTabID)
            }
        }
        stopOpenCodeModelsSubscription()
        stopCursorModelsSubscription()
        uiRefreshTask?.cancel()
        uiRefreshTask = nil
        visibleTabSnapshotFetchTask?.cancel()
        visibleTabSnapshotFetchTask = nil
        visibleTabSnapshotFetchNeedsRerun = false
        pendingUIRefreshScopesByTabID.removeAll()
        pendingAssistantPresentationByTabID.removeAll()

        #if DEBUG
            let teardownStartMS = restorePerfRecorder.timestampMSIfEnabled()
            let teardownSessionCount = sessions.count
        #endif
        // An earlier adoption in its last steps still installs its host. This one has to start from that host.
        if workspaceAdoptionState.installWaiters != nil {
            await withCheckedContinuation { workspaceAdoptionState.installWaiters?.append($0) }
            guard sessionIndexStore.isOwnerCurrent(owner) else { return }
        }
        let outgoing = runtimeHost
        // The old host keeps the composer's text until the new one is there, or for good if this adoption gives up.
        let newTabIDs = Set(workspace?.composeTabs.map(\.id) ?? [])
        let newLocation = workspace.flatMap {
            $0.isEphemeral || suppressesAgentSessionPersistence
                ? nil : WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL())
        }
        outgoing.w25EnqueueDraftOp { host in
            host.scope.drafts.expect(tabIDs: newTabIDs, of: owner.workspaceID, locate: { newLocation })
        }
        let presenterWindowID = windowID
        let activityCoordinator = workspaceManager?.workspaceActivityCoordinator ?? WindowStatesManager.shared.workspaceActivityCoordinator
        let activationLease: WorkspaceActivityCoordinator.ActivationLease?
        if canonicalWorkspaceHostPreparation != nil, let workspace {
            guard let lease = activityCoordinator.beginActivation(workspaceID: workspace.id) else {
                Self.workspaceActivationLog.error("Activation refused by workspace activity coordinator. window=\(presenterWindowID) epoch=\(owner.activationEpoch)")
                workspaceSwitchInFlight = false
                activeSessionLoadInProgressTabID = nil
                completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
                return
            }
            activationLease = lease
        } else {
            activationLease = nil
        }
        defer { if let activationLease { activityCoordinator.endActivation(activationLease) } }
        // Even if an explicit drain has already claimed it, never send an independent
        // owner through the legacy presentation teardown.
        let preservesOrigin = await outgoing.w25_hasWorkspaceActivation()
        var prepared: AgentSessionRuntimeHost?
        var retainedWriterIdentity: AgentSessionRuntimeStore.WriterIdentity?
        var destination: AgentSessionRuntimeHost?
        func ownsCurrentPresentation() -> Bool {
            !hasPreparedForWindowClose && !hasDetachedClosingPresentation && runtimeHost === outgoing
                && sessionIndexStore.isOwnerCurrent(owner)
                && sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace)
        }
        func adoptionIsCurrent() -> Bool {
            !Task.isCancelled && ownsCurrentPresentation()
        }
        func settleRefusedDestination(_ reason: String) {
            guard ownsCurrentPresentation() else { return }
            Self.workspaceActivationLog.error("Activation refused. window=\(presenterWindowID) epoch=\(owner.activationEpoch) reason=\(reason, privacy: .public)")
            workspaceSwitchInFlight = false
            activeSessionLoadInProgressTabID = nil
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        }
        func abandonPreparedDestination() {
            // There are no admitted writers in an unpublished candidate. Release its exact
            // activation and execution lease through the normal drain, without blocking adoption.
            if let prepared, runtimeHost !== prepared {
                Task { await prepared.w25_abandonPreparedDestination() }
            }
        }
        if let workspace, let prepare = canonicalWorkspaceHostPreparation {
            switch await outgoing.w25_resolveWorkspaceExecutionDestination(
                workspaceID: workspace.id,
                orderedTabs: w25_orderedTabs(for: workspace)
            ).kind {
            case let .retained(writerIdentity, host):
                retainedWriterIdentity = writerIdentity
                destination = host
            case .blocked:
                settleRefusedDestination("saved carrier writer unavailable for presentation")
                return
            case .unowned:
                do {
                    prepared = try await prepare(workspace, owner, sessionIndexStore)
                    destination = prepared
                    #if DEBUG
                        await test_afterPreparingWorkspaceHost?(owner)
                    #endif
                } catch {
                    settleRefusedDestination("host preparation failed (\(type(of: error)))")
                    return
                }
            }
        } else if preservesOrigin, workspace != nil {
            // A canonical host is never retargeted to cover for missing destination composition.
            settleRefusedDestination("missing host preparation")
            return
        }
        func destinationIsCurrent() async -> Bool {
            guard let destination, let workspace else { return true }
            let visible = workspaceManager?.activeWorkspace ?? workspace
            guard visible.id == workspace.id else { return false }
            return await outgoing.w25_checkDestinationHostCurrency(
                destination: destination,
                owner: owner,
                retainedWriterIdentity: retainedWriterIdentity,
                workspaceID: visible.id,
                orderedTabs: w25_orderedTabs(for: visible)
            )
        }
        guard adoptionIsCurrent(), await destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("prepared host failed adoption checks")
            return
        }
        var boundSessionIDsToRelease: [UUID] = []
        if !preservesOrigin {
            let currentWorkspaceTabIDs = (workspaceManager?.activeWorkspace ?? workspace)?.composeTabs.map(\.id) ?? []
            let boundSessionIDsByTabID: [UUID: UUID] = Dictionary(
                uniqueKeysWithValues: w25_tabSessionSnapshotsByTabID.keys.compactMap { tabID in
                    boundSessionID(for: tabID).map { (tabID, $0) }
                }
            )
            for tabID in w25_tabSessionSnapshotsByTabID.keys {
                removePendingUIRefresh(for: tabID)
            }
            guard let teardown = await outgoing.w25_teardownLegacyScopeForWorkspaceSwitch(
                // A new window is typed into before its first host is there. That text moves with the switch.
                preservesDrafts: preservesDrafts || destination != nil,
                currentWorkspaceTabIDs: currentWorkspaceTabIDs,
                boundSessionIDsByTabID: boundSessionIDsByTabID,
                approvalStore: applyEditsApprovalStore,
                adoptionIsCurrent: {
                    await adoptionIsCurrent()
                },
                cancelActiveRunForTab: { [weak self] tabID in
                    guard let self else { return }
                    await self.cancelAgentRun(tabID: tabID, origin: .internalLifecycle)
                }
            ) else {
                abandonPreparedDestination()
                settleRefusedDestination("adoption cancelled during legacy cleanup")
                return
            }
            boundSessionIDsToRelease = teardown.boundSessionIDsToRelease
            tabDraftText = preservesDrafts ? teardown.retryDraftsByTabID : [:]
            w25_clearSessionMirrorsOnly()
        }
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.discardPrepared",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "sessionCount": "\(teardownSessionCount)",
                    "duration": teardownStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
            let clearStateStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        func draftTextsToMove() -> [UUID: String] {
            guard let workspace else { return [:] }
            // Only move drafts for tabs still owned by this workspace. Capture after any
            // suspension during preparation so edits made while Retry runs are included.
            // Another workspace can be active by now.
            let current = workspaceManager?.workspace(withID: workspace.id) ?? workspace
            return Dictionary(uniqueKeysWithValues: current.composeTabs.compactMap { tab in
                // Without a retry, only what was typed here before this workspace's own chats arrived.
                guard preservesDrafts || outgoing.w25_liveSession(for: tab.id) == nil else { return nil }
                let cached = outgoing.w25CachedDraftText(for: tab.id)
                if !cached.isEmpty { return (tab.id, cached) }
                guard preservesDrafts else { return nil }
                let text = w25_liveTabSnapshot(for: tab.id)?.draftText ?? tabDraftText[tab.id]?.text
                return text.flatMap { $0.isEmpty ? nil : (tab.id, $0) }
            })
        }
        // Clear the departing presenter's projection, not the retained execution state.
        transcriptRestoration.removeAll()
        ui.statusPills.clearTabCaches()
        activeTranscriptPresentationScope = nil
        if workspace == nil {
            workspaceSwitchInFlight = false
            if !preservesOrigin { clearBindings() }
        }
        tabsWithActiveAgentRun.removeAll()
        mcpControlledTabIDs.removeAll()
        sidebarObservedRunStateByTabID.removeAll()
        // No session created after this point belongs to this adoption's discard. Release only
        // our fence; an adoption queued during cancellation owns its own, newer fence.
        if destination == nil { finishDestructiveWorkspaceAdoption(owner) }
        // End of the no-await ownership-transfer slice. The awaits below are
        // safe after discard: worktree release is keyed by session ID and does
        // not read `sessions`, and window-scope approval cleanup is
        // window-scoped.
        for sessionID in boundSessionIDsToRelease {
            await releaseSessionWorktreeOwnership(sessionID: sessionID)
        }
        if !preservesOrigin || outgoing.route.identity.routeID != windowID {
            let incomingTabIDs = Set((workspaceManager?.activeWorkspace ?? workspace)?.composeTabs.map(\.id) ?? [])
            await applyEditsApprovalStore.cleanupWindowScopes(
                windowID: windowID,
                reason: "Cancelled due to workspace switch",
                excludingTabIDs: incomingTabIDs
            )
        }
        logAgentSessionDiscoveryAdoption(owner: owner, workspace: workspace, stage: 3)
        guard adoptionIsCurrent(), await destinationIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("destination changed during workspace cleanup")
            return
        }
        if preservesOrigin {
            withdrawUnpublishedComposerSubmissionsForPresentationLoss()
            guard adoptionIsCurrent(), await destinationIsCurrent() else {
                abandonPreparedDestination()
                settleRefusedDestination("destination changed while withdrawing unpublished input")
                return
            }
            // Deletion or explicit retirement may have taken the exact origin while preparation
            // or cleanup was suspended. Its drain owns release; never re-retain a retiring scope.
            let departingSummary = await outgoing.w25_finalizeDepartingOriginHost(
                newWorkspaceID: workspace?.id,
                isDeletingWorkspace: { [activityCoordinator] departingWorkspaceID in
                    await activityCoordinator.isDeleting(workspaceID: departingWorkspaceID)
                }
            )
            // The new session-index owner has already invalidated this window's old presentation
            // attachment. Honor any remaining current presenter before pausing the outgoing route.
            if departingSummary.shouldPauseOversight,
               let departingWorkspaceID = departingSummary.departingWorkspaceID
            {
                await pauseAgentSessionLinksForWorkspaceSwitch(
                    routeID: departingSummary.routeID,
                    workspaceID: departingWorkspaceID
                )
                guard adoptionIsCurrent(), await destinationIsCurrent() else {
                    abandonPreparedDestination()
                    settleRefusedDestination("destination changed while pausing oversight")
                    return
                }
            }
        }
        // The last check. From here on the host is installed.
        guard adoptionIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("destination changed before its host was installed")
            return
        }
        if preservesOrigin { detachRunPresentation() }
        if let destination {
            workspaceAdoptionState.installWaiters = []
            defer {
                let waiters = workspaceAdoptionState.installWaiters
                workspaceAdoptionState.installWaiters = nil
                waiters?.forEach { $0.resume() }
            }
            if let customSaver = w25_customPersistenceSaverOverride {
                destination.w25_setPersistenceSaverOverrideSync(customSaver)
            }
            if bypassesAgentSessionPersistenceSuppressionForTesting {
                destination.w25_setBypassesPersistenceSuppressionOverrideSync(true)
            }
            destination.w25_setProviderSwitchExactOwnerProbeSync(providerSwitchExactOwnerProbe)
            destination.w25_setOpenProviderSwitchPreviewTargetSync(
                providerSwitchPreview.map { ($0.tabID, $0.destination) }
            )
            #if DEBUG
                if let providerSwitchStart = test_providerSwitchStart {
                    destination.w25_setProviderSwitchStartOverrideSync(providerSwitchStart)
                }
            #endif
            await w25_drainPendingDraftWrites()
            #if DEBUG
                await test_beforeMovingDrafts?()
            #endif
            let movedDrafts = destination !== outgoing ? draftTextsToMove() : nil
            let adoptedSnapshot = await destination.w25_adoptDestinationHost(
                movedDrafts: movedDrafts,
                owner: owner,
                sessionIndexStore: sessionIndexStore,
                inputs: w25_captureWorkspaceInputs(),
                callbacks: w25_makeHostPresentationCallbacks(for: destination)
            )
            let typedDrafts = movedDrafts == nil ? [:] : draftTextsToMove()
            workspaceHostBinding.host = destination
            w25_applyBootstrapSnapshot(adoptedSnapshot)
            if let movedDrafts {
                let tabIDs = Set(movedDrafts.keys).union(typedDrafts.keys)
                for tabID in tabIDs {
                    // The tab may be closed by now. That says nothing about text that was moved.
                    let cached = outgoing.w25CachedDraftText(for: tabID)
                    let moved = movedDrafts[tabID] ?? "", typed = cached.isEmpty ? typedDrafts[tabID] ?? "" : cached
                    guard typed != moved else { continue }
                    let draft = destination.w25CachedDraftState(for: tabID)
                    storeDraftText(
                        for: tabID, AgentSessionRuntimeHost.w25ReplacingMovedText(moved, with: typed, in: draft.snapshot.text),
                        acknowledgingThrough: draft.replacementSequence
                    )
                }
                // A copy left behind would come back as a new draft on the next switch.
                if !tabIDs.isEmpty {
                    outgoing.w25EnqueueDraftOp { host in
                        for tabID in tabIDs where host.scope.sessions[tabID] == nil {
                            host.scope.drafts.store(tabID: tabID, text: "")
                        }
                    }
                }
            }
            if destination !== outgoing {
                providerSwitchPreview = nil
                providerSwitchBackgroundOutcome = nil
            }
            if preservesOrigin, outgoing !== destination { retireEmptyDetachedHost(outgoing) }
            finishDestructiveWorkspaceAdoption(owner)
            synchronizeRunPresentationAttachments(previous: [:], showsReturnedText: true)
            completeWorkspaceAdoption(owner)
            if !isActiveUISyncSuppressed {
                // Until the editor has loaded again, what is typed into it is refused.
                syncComposerUIState()
                ui.composer.screenUpdates.redrawNow(ui.composer.objectWillChange)
            }
            agentSessionLinkProjectionDidChange()
            guard sessionIndexStore.isOwnerCurrent(owner), runtimeHost === destination,
                  !hasDetachedClosingPresentation, !hasPreparedForWindowClose
            else {
                // Without a chat, this host ends at the next switch. Text that was moved here must be saved by then.
                if let workspace {
                    let workflowsByID = Dictionary(uniqueKeysWithValues: workflowStore.allWorkflows.map { ($0.id, $0) })
                    Task { await destination.w25OpenUnsentText(workspaceID: workspace.id, workflowsByID: workflowsByID) }
                }
                // The closing window ended only the host it had before.
                if hasDetachedClosingPresentation || hasPreparedForWindowClose { retireEmptyDetachedHost(destination) }
                return
            }
        } else {
            completeWorkspaceAdoption(owner)
        }
        openUnsentText(for: owner)
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.clearState",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace?.id),
                    "duration": clearStateStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
        scheduleSkillCatalogRefresh()

        guard let workspace else {
            activeSessionLoadInProgressTabID = nil
            if preservesOrigin, !isActiveUISyncSuppressed {
                syncComposerUIState(tabID: nil)
            }
            // A window with no workspace has no bindings to describe, which is a settled answer
            // rather than an unfinished one. Not completing here would make restoration wait forever
            // on a window that will never register a binding.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(nil),
                        "outcome": "noWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        refreshSessionListCache(for: workspace, owner: owner)
        #if DEBUG
            restorePerfRecorder.event(
                "agentMode.workspaceSwitch.refreshScheduled",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activeTabID": restorePerfRecorder.shortID(workspace.activeComposeTabID),
                    "baselineTabs": "\(sidebarRestoreBaseline?.entries.count ?? 0)"
                ]
            )
        #endif
        let resolvedActiveTabID = workspaceManager?.activeWorkspace?.activeComposeTabID ?? workspace.activeComposeTabID
        if let resolvedActiveTabID {
            activeSessionLoadInProgressTabID = resolvedActiveTabID
            // The workspace's compose-tab bindings are installed by now, so this window can describe
            // them. Only the active tab hydrates; the rest stay lazy and are described, not loaded.
            completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
            onTabChanged(resolvedActiveTabID, allowDuringWorkspaceSwitch: true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "activeTabChanged",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
            return
        }
        activeSessionLoadInProgressTabID = nil
        completeAgentSessionLinkDiscoveryEpoch(discoveryEpoch)
        if workspace.composeTabs.isEmpty {
            workspaceSwitchInFlight = false
            clearBindings()
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "emptyWorkspace",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        } else {
            setActiveTranscriptBindingsHydrated(true)
            #if DEBUG
                restorePerfRecorder.event(
                    "agentMode.workspaceSwitch.end",
                    fields: [
                        "windowID": "\(windowID)",
                        "workspaceID": restorePerfRecorder.shortID(workspace.id),
                        "outcome": "bindingsHydrated",
                        "duration": workspaceSwitchStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            #endif
        }
    }

    private func persistedSidebarTabs(for workspace: WorkspaceModel) -> [ComposeTabState] {
        let activeTabIDs = Set(workspace.composeTabs.map(\.id))
        return workspace.composeTabs + workspace.stashedTabs.map(\.tab)
            .filter { !activeTabIDs.contains($0.id) }
    }

    func refreshSessionListCache(
        for workspace: WorkspaceModel,
        owner explicitOwner: SessionIndexOwner? = nil
    ) {
        guard let owner = explicitOwner ?? sessionIndexOwner,
              owner.workspaceID == workspace.id,
              sessionIndexStore.isOwnerCurrent(owner)
        else {
            return
        }

        #if DEBUG
            let requestBuildStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        let persistedTabs = persistedSidebarTabs(for: workspace)
        var tabNameByID: [UUID: String] = [:]
        tabNameByID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            tabNameByID[tab.id] = tab.name
        }
        let validTabIDs = Set(tabNameByID.keys)
        var boundSessionIDByTabID: [UUID: UUID] = [:]
        boundSessionIDByTabID.reserveCapacity(persistedTabs.count)
        for tab in persistedTabs {
            if let activeAgentSessionID = tab.activeAgentSessionID {
                boundSessionIDByTabID[tab.id] = activeAgentSessionID
            }
        }
        for (tabID, snapshot) in w25_tabSessionSnapshotsByTabID where validTabIDs.contains(tabID) {
            if let sessionID = snapshot.activeAgentSessionID {
                boundSessionIDByTabID[tabID] = sessionID
            } else {
                boundSessionIDByTabID.removeValue(forKey: tabID)
            }
        }
        let prioritizedTabID = workspace.activeComposeTabID
        let fullRequest = AgentSessionSidebarBuildRequest(
            workspace: workspace,
            tabNameByID: tabNameByID,
            validTabIDs: validTabIDs,
            boundSessionIDByTabID: boundSessionIDByTabID,
            prioritizedTabID: nil
        )
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.requestBuilt",
                fields: [
                    "windowID": "\(windowID)",
                    "workspaceID": restorePerfRecorder.shortID(workspace.id),
                    "activationEpoch": "\(owner.activationEpoch)",
                    "duration": requestBuildStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured",
                    "persistedTabs": "\(persistedTabs.count)",
                    "validTabs": "\(validTabIDs.count)",
                    "boundSessions": "\(boundSessionIDByTabID.count)",
                    "baselineTabs": "\(ownerValidatedSidebarRestoreBaseline?.entries.count ?? 0)",
                    "hasPrioritizedTab": "\(prioritizedTabID != nil)",
                    "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID)
                ]
            )
        #endif

        cancelSessionIndexRefresh()
        sessionListCacheGeneration &+= 1
        let token = SessionIndexRefreshToken(owner: owner, generation: sessionListCacheGeneration)
        activeSessionIndexRefreshToken = token
        // Pending, deferred or replaced index sides transfer to this token without release (§5.5).
        sessionIndexStore.beginSidebarRestoreIndex(generation: token.generation, owner: owner)
        activeSessionIndexRefreshWorkspace = workspace
        activeSessionIndexRefreshValidTabIDs = validTabIDs
        activeSessionIndexRefreshBoundSessionIDByTabID = boundSessionIDByTabID
        activeSessionIndexRefreshBaselineEntries = sessionIndex
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        sessionIndexStore.setSessionListCacheReady(false, for: owner)

        let prioritizedBuilder = sidebarPrioritizedIndexBuilder
        let streamBuilder = sidebarIndexStreamBuilder
        let restoreBatchSize = Self.sessionSidebarRestoreBatchSize(forPersistedTabCount: persistedTabs.count)
        sessionListCacheTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            #if DEBUG
                let taskStartMS = restorePerfRecorder.timestampMSIfEnabled()
                var prioritizedDurationMS: Double?
                var streamDurationMS: Double?
                var streamBatchCount = 0
                var streamEntryCount = 0
            #endif
            do {
                if let prioritizedTabID, let prioritizedTabName = tabNameByID[prioritizedTabID] {
                    let prioritizedBoundSessionIDByTabID = boundSessionIDByTabID[prioritizedTabID]
                        .map { [prioritizedTabID: $0] } ?? [:]
                    #if DEBUG
                        let prioritizedStartMS = restorePerfRecorder.timestampMSIfEnabled()
                    #endif
                    let prioritizedResult = try await prioritizedBuilder(
                        AgentSessionSidebarBuildRequest(
                            workspace: workspace,
                            tabNameByID: [prioritizedTabID: prioritizedTabName],
                            validTabIDs: [prioritizedTabID],
                            boundSessionIDByTabID: prioritizedBoundSessionIDByTabID
                        )
                    )
                    #if DEBUG
                        if let prioritizedStartMS {
                            prioritizedDurationMS = restorePerfRecorder.elapsedMS(since: prioritizedStartMS)
                        }
                    #endif
                    guard !Task.isCancelled else { return }
                    await applySidebarIndexBatch(
                        AgentSessionSidebarBuildBatch(
                            entriesBySessionID: prioritizedResult.entriesBySessionID,
                            preferredSessionIDByTabID: prioritizedResult.preferredSessionIDByTabID
                        ),
                        token: token,
                        isFullRefresh: false
                    )
                }
                await Task.yield()
                guard await notePrioritizedActiveSessionRestoreStatus(
                    token: token,
                    prioritizedTabID: prioritizedTabID
                ) else {
                    return
                }

                var streamRetryCount = 0
                while true {
                    do {
                        #if DEBUG
                            let streamStartMS = restorePerfRecorder.timestampMSIfEnabled()
                        #endif
                        let stream = await streamBuilder(fullRequest, restoreBatchSize)
                        for try await batch in stream {
                            #if DEBUG
                                streamBatchCount += 1
                                streamEntryCount += batch.entriesBySessionID.count
                            #endif
                            guard !Task.isCancelled else { return }
                            await applySidebarIndexBatch(
                                batch,
                                token: token,
                                isFullRefresh: true
                            )
                        }
                        guard !Task.isCancelled else { return }
                        #if DEBUG
                            if let streamStartMS {
                                streamDurationMS = restorePerfRecorder.elapsedMS(since: streamStartMS)
                            }
                        #endif
                        break
                    } catch {
                        guard !Task.isCancelled else { return }
                        guard streamRetryCount < Self.sessionSidebarRestoreRetryLimit,
                              await prepareSidebarIndexStreamRetry(token: token)
                        else {
                            throw error
                        }
                        streamRetryCount += 1
                        #if DEBUG
                            restorePerfRecorder.log(
                                "agentSessionIndex.refreshRetry windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) retry=\(streamRetryCount) error=\(String(describing: error))"
                            )
                        #endif
                        await Task.yield()
                    }
                }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshComplete windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) retries=\(streamRetryCount) prioritized=\(prioritizedDurationMS.map(restorePerfRecorder.formatMS) ?? "notRun") stream=\(streamDurationMS.map(restorePerfRecorder.formatMS) ?? "notMeasured") total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS))"
                        )
                    }
                #endif
                let missing = await applySidebarIndexCompletion(token: token, inspectMissing: explicitOwner != nil)
                await migrateMissingConversations(workspace: workspace, owner: owner, missing: missing)
            } catch {
                guard !Task.isCancelled else { return }
                #if DEBUG
                    if let taskStartMS {
                        restorePerfRecorder.log(
                            "agentSessionIndex.refreshFailure windowID=\(windowID) workspaceID=\(restorePerfRecorder.shortID(workspace.id)) activationEpoch=\(owner.activationEpoch) generation=\(token.generation) batches=\(streamBatchCount) streamEntries=\(streamEntryCount) total=\(restorePerfRecorder.formatElapsedMS(since: taskStartMS)) error=\(String(describing: error))"
                        )
                    }
                #endif
                await applySidebarIndexFailure(token: token)
            }
        }
    }

    func shouldAcceptSidebarIndexEntry(_ entry: AgentSessionIndexEntry) -> Bool {
        switch persistentBindingResolution(for: entry.id) {
        case let .unique(tabID):
            return tabID == entry.tabID
        case .ambiguous:
            return false
        case .notFound:
            if let liveBinding = w25_tabSessionSnapshotsByTabID[entry.tabID]?.activeAgentSessionID {
                return liveBinding == entry.id
            }
            if let workspaceBinding = workspaceManager?.activeAgentSessionID(forTabID: entry.tabID) {
                return workspaceBinding == entry.id
            }
            return true
        }
    }

    func shouldAcceptSidebarIndexEntry(
        _ entry: AgentSessionIndexEntry,
        token: SessionIndexRefreshToken
    ) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner),
              activeSessionIndexRefreshValidTabIDs.contains(entry.tabID)
        else {
            return false
        }
        if let explicitSessionID = activeSessionIndexRefreshBoundSessionIDByTabID[entry.tabID] {
            return explicitSessionID == entry.id
        }
        if activeSessionIndexRefreshBoundSessionIDByTabID.contains(where: { tabID, sessionID in
            sessionID == entry.id && tabID != entry.tabID
        }) {
            return false
        }
        if let liveBinding = w25_tabSessionSnapshotsByTabID[entry.tabID]?.activeAgentSessionID {
            return liveBinding == entry.id
        }
        return true
    }

    private func applySidebarIndexBatch(
        _ batch: AgentSessionSidebarBuildBatch,
        token: SessionIndexRefreshToken,
        isFullRefresh: Bool
    ) {
        #if DEBUG
            let applyStartMS = restorePerfRecorder.timestampMSIfEnabled()
        #endif
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        var acceptedEntries: [UUID: AgentSessionIndexEntry] = [:]
        var updatedTabIDs: Set<UUID> = []
        for (sessionID, entry) in batch.entriesBySessionID
            where shouldAcceptSidebarIndexEntry(entry, token: token)
        {
            acceptedEntries[sessionID] = entry
            updatedTabIDs.insert(entry.tabID)
        }
        for tabID in batch.preferredSessionIDByTabID.keys
            where activeSessionIndexRefreshValidTabIDs.contains(tabID)
        {
            updatedTabIDs.insert(tabID)
        }

        if isFullRefresh {
            activeSessionIndexRefreshFullEntries.merge(acceptedEntries) { _, new in new }
            activeSessionIndexRefreshHasPublishedFullBatch = true
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            provisional.merge(activeSessionIndexRefreshFullEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        } else if !activeSessionIndexRefreshHasPublishedFullBatch {
            activeSessionIndexRefreshPrioritizedEntries.merge(acceptedEntries) { _, new in new }
            var provisional = activeSessionIndexRefreshBaselineEntries
            provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
            publishSessionIndexReplacement(provisional, token: token)
        }
        let resumeTriggered = resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: updatedTabIDs)
        #if DEBUG
            restorePerfRecorder.event(
                "agentSessionIndex.applyBatch",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "isFullRefresh": "\(isFullRefresh)",
                    "entries": "\(batch.entriesBySessionID.count)",
                    "acceptedEntries": "\(acceptedEntries.count)",
                    "updatedTabs": "\(updatedTabIDs.count)",
                    "sessionIndexAfter": "\(sessionIndex.count)",
                    "resumeTriggered": "\(resumeTriggered)",
                    "total": applyStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                ]
            )
        #endif
    }

    @discardableResult
    func resumePendingActiveSessionLoadIfNeeded(updatedTabIDs: Set<UUID>) -> Bool {
        guard let targetTabID = activeSessionLoadInProgressTabID,
              updatedTabIDs.contains(targetTabID)
        else {
            return false
        }
        guard explicitActiveSessionID(for: targetTabID) != nil else {
            return false
        }
        guard workspaceManager?.isSwitchingWorkspace != true else {
            return false
        }
        onTabChanged(targetTabID)
        return true
    }

    private func prepareSidebarIndexStreamRetry(token: SessionIndexRefreshToken) -> Bool {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return false
        }

        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        var provisional = activeSessionIndexRefreshBaselineEntries
        provisional.merge(activeSessionIndexRefreshPrioritizedEntries) { _, new in new }
        publishSessionIndexReplacement(provisional, token: token)
        return true
    }

    /// Terminal index outcome for the current token: staged into an active restoration join (released
    /// once the selected side settles), otherwise published directly as an ordinary metadata refresh.
    private func finishSessionIndexRefresh(
        token: SessionIndexRefreshToken,
        entries: [UUID: AgentSessionIndexEntry],
        outcome: AgentSidebarRestoreJoin.IndexOutcome,
        ready: Bool
    ) {
        // A released join no longer absorbs stale callbacks; readiness needs the same token fence
        // as replacement publication, even when the positional deadline has already expired.
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else { return }
        let staged = sessionIndexStore.recordSidebarRestoreIndexTerminal(
            generation: token.generation,
            owner: token.owner,
            outcome: outcome,
            entries: entries,
            ready: ready
        )
        #if DEBUG
            restorePerfRecorder.event(
                "sidebarRestore.indexTerminal",
                fields: [
                    "windowID": "\(windowID)",
                    "activationEpoch": "\(token.owner.activationEpoch)",
                    "generation": "\(token.generation)",
                    "outcome": String(describing: outcome),
                    "staged": "\(staged)",
                    "released": "\(sessionIndexStore.sidebarRestoreBaseline == nil)"
                ]
            )
        #endif
        guard !staged else { return }
        publishSessionIndexReplacement(entries, token: token)
        sessionIndexStore.setSessionListCacheReady(ready, for: token.owner)
    }

    private func applySidebarIndexCompletion(token: SessionIndexRefreshToken, inspectMissing: Bool) -> [UUID: UUID] {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return [:]
        }
        let missing = inspectMissing ? activeSessionIndexRefreshBoundSessionIDByTabID.filter {
            activeSessionIndexRefreshFullEntries[$0.value] == nil
        } : [:]
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshFullEntries,
            outcome: .success,
            ready: true
        )
        sessionListCacheTask = nil
        activeSessionIndexRefreshToken = nil
        activeSessionIndexRefreshWorkspace = nil
        activeSessionIndexRefreshValidTabIDs.removeAll()
        activeSessionIndexRefreshBoundSessionIDByTabID.removeAll()
        activeSessionIndexRefreshBaselineEntries.removeAll()
        activeSessionIndexRefreshPrioritizedEntries.removeAll()
        activeSessionIndexRefreshFullEntries.removeAll()
        activeSessionIndexRefreshHasPublishedFullBatch = false
        return missing
    }

    private func applySidebarIndexFailure(token: SessionIndexRefreshToken) {
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            return
        }
        // Existing conservative rollback: partial reads never imply authoritative deletion.
        finishSessionIndexRefresh(
            token: token,
            entries: activeSessionIndexRefreshBaselineEntries,
            outcome: .failed,
            ready: false
        )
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

    private func notePrioritizedActiveSessionRestoreStatus(
        token: SessionIndexRefreshToken,
        prioritizedTabID: UUID?
    ) -> Bool {
        #if DEBUG
            let waitStartMS = restorePerfRecorder.timestampMSIfEnabled()
            func logActiveRestoreWait(outcome: String, waited: Bool) {
                restorePerfRecorder.event(
                    "agentSessionIndex.activeRestoreWait",
                    fields: [
                        "windowID": "\(windowID)",
                        "generation": "\(token.generation)",
                        "prioritizedTabID": restorePerfRecorder.shortID(prioritizedTabID),
                        "outcome": outcome,
                        "waited": "\(waited)",
                        "duration": waitStartMS.map { restorePerfRecorder.formatElapsedMS(since: $0) } ?? "notMeasured"
                    ]
                )
            }
        #endif
        guard let prioritizedTabID else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "noPrioritizedTab", waited: false)
            #endif
            return shouldContinue
        }
        guard activeSessionIndexRefreshToken == token,
              sessionIndexStore.isOwnerCurrent(token.owner)
        else {
            #if DEBUG
                logActiveRestoreWait(outcome: "generationChangedBeforeStatus", waited: false)
            #endif
            return false
        }
        guard activeSessionLoadInProgressTabID == prioritizedTabID else {
            #if DEBUG
                logActiveRestoreWait(outcome: "notActiveLoadingTarget", waited: false)
            #endif
            return true
        }
        guard w25_tabSessionSnapshotsByTabID[prioritizedTabID]?.hasPersistedLoadTask == true else {
            let shouldContinue = activeSessionIndexRefreshToken == token
                && sessionIndexStore.isOwnerCurrent(token.owner)
            #if DEBUG
                logActiveRestoreWait(outcome: "notWaitingNoPersistedLoadTask", waited: false)
            #endif
            return shouldContinue
        }
        #if DEBUG
            logActiveRestoreWait(outcome: "notWaitingLoadInProgress", waited: false)
        #endif
        return true
    }

    func preflightComposeTabsRemoval(
        _ tabIDs: Set<UUID>,
        reason _: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> PromptViewModel.ComposeTabRemovalDecision {
        guard workspaceManager?.workspaces.contains(where: { $0.id == workspaceID }) == true else {
            return .abort(.init(
                stage: .requiredSessionFlush,
                tabID: nil,
                message: "The owning workspace changed before required session persistence."
            ))
        }
        let proof = PromptViewModel.exactRemovalPreflightProof
        let operationIsCurrent: (@Sendable () async -> Bool)? = proof.map { proofCheck in
            { await proofCheck() }
        }
        await runtimeHost.w25_updateWorkspaceInputs(w25_captureWorkspaceInputs())
        return await runtimeHost.w25_preflightComposeTabsRemoval(
            tabIDs: tabIDs.sorted(by: { $0.uuidString < $1.uuidString }),
            workspaceID: workspaceID,
            hasExactProof: proof != nil,
            operationIsCurrent: operationIsCurrent
        )
    }

    var ownedSubagentRetirementOverride: (@AgentSessionActor (TabSession) async -> Void)? {
        #if DEBUG
            test_providerSwitchRetirement
        #else
            nil
        #endif
    }

    /// The stash is committed but no listener has had a chance to restore its tab yet.
    /// Detach exact runtime resources now; the returned settlement does not depend on stash survival.
    func prepareExactStashRuntimeCleanup(
        bindings: [UUID: UUID?], workspaceID: UUID
    ) async -> PromptViewModel.ExactStashSettlement {
        let retiringHost = runtimeHost
        let releasePermits = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let activeMatches = workspaceManager?.activeWorkspaceID == workspaceID
        let beforeWorktreeRelease: (@Sendable (UUID) async -> Void)? = {
            #if DEBUG
                if let hook = test_beforeExactStashWorktreeRelease {
                    return { ownerID in await hook(ownerID) }
                }
            #endif
            return nil
        }()
        let detached = await retiringHost.w25_prepareExactStashDetachSync(
            bindings: bindings,
            activeWorkspaceIDMatches: activeMatches,
            approvalStore: applyEditsApprovalStore,
            retirementOverride: ownedSubagentRetirementOverride,
            workspaceFileContextStore: workspaceFileContextStore,
            consumeReleasePermit: { boundID in
                releasePermits.withLock { $0.remove(boundID) != nil }
            },
            beforeWorktreeRelease: beforeWorktreeRelease
        )
        for tabID in detached.detachedTabs {
            w25_removeSessionMirrorOnly(tabID: tabID)
            transcriptRestoration.removeTab(tabID)
            removePendingUIRefresh(for: tabID)
        }
        releasePermits.withLock { $0 = detached.detachedOwners }
        // A restore publishes its compose binding before it can acquire worktree roots.
        // Revoke synchronously on publication, then claim at the store's mutation boundary.
        let observation = detached.detachedOwners.isEmpty ? nil : workspaceManager?.$workspaces.sink { workspaces in
            let workspace = workspaces.first { $0.id == workspaceID }
            releasePermits.withLock { permits in
                if let workspace {
                    permits.subtract(workspace.composeTabs.lazy.compactMap(\.activeAgentSessionID))
                } else {
                    permits.removeAll()
                }
            }
        }
        cleanupSidebarRunAttention(tabIDs: detached.detachedTabs)
        if !mcpControlledTabIDs.isDisjoint(with: detached.detachedTabs) {
            mcpControlledTabIDs.subtract(detached.detachedTabs)
        }
        return {
            defer { observation?.cancel() }
            await detached.settle()
            return detached.issues
        }
    }

    func handleComposeTabsDidRemove(
        _ tabIDs: Set<UUID>,
        reason: PromptViewModel.ComposeTabRemovalReason,
        workspaceID: UUID
    ) async -> [PromptViewModel.ComposeTabPostRemovalIssue] {
        // The exact stash's runtime was detached synchronously at projection commit.
        guard !PromptViewModel.hasExactPostStashCleanup else { return [] }
        let removalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
        var issues: [PromptViewModel.ComposeTabPostRemovalIssue] = []
        let orderedTabIDs = tabIDs.sorted(by: { $0.uuidString < $1.uuidString })

        func tabIsRemoved(_ tabID: UUID, from workspace: WorkspaceModel) -> Bool {
            !workspace.composeTabs.contains(where: { $0.id == tabID })
                && !workspace.stashedTabs.contains(where: { $0.tab.id == tabID })
        }

        let runtimeCleanupTabIDs: Set<UUID> = if workspaceManager == nil {
            tabIDs
        } else if let removalWorkspace {
            Set(tabIDs.filter { tabID in
                guard PromptViewModel.permitsPostStashCleanup(tabID: tabID) else { return false }
                return switch reason {
                case .stash:
                    !removalWorkspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: removalWorkspace)
                }
            })
        } else {
            []
        }
        if removalWorkspace != nil {
            issues.append(contentsOf: tabIDs.subtracting(runtimeCleanupTabIDs).map { tabID in
                .init(
                    tabID: tabID,
                    reason: reason,
                    message: "The chat was recreated before runtime cleanup."
                )
            })
        }

        if workspaceManager != nil, workspaceManager?.activeWorkspaceID != workspaceID {
            if reason != .stash {
                if let removalWorkspace {
                    let durableTabIDs = Set(tabIDs.filter { tabIsRemoved($0, from: removalWorkspace) })
                    let reintroducedTabIDs = tabIDs.subtracting(durableTabIDs)
                    issues.append(contentsOf: reintroducedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The chat was recreated before durable cleanup."
                        )
                    })
                    durableTabIDs.forEach { runtimeHost.w25CurrentUnsentTextStore.discard($0, in: workspaceID) }
                    let failures = await agentSessionsBatchDeleter(durableTabIDs, removalWorkspace)
                    issues.append(contentsOf: failures.map { tabID, failure in
                        .init(tabID: tabID, reason: reason, message: failure.localizedDescription)
                    })
                } else {
                    issues.append(contentsOf: orderedTabIDs.map { tabID in
                        .init(
                            tabID: tabID,
                            reason: reason,
                            message: "The owning workspace is no longer available for durable cleanup."
                        )
                    })
                }
            }
            return issues
        }
        let orderedRuntimeCleanupTabIDs = orderedTabIDs.filter(runtimeCleanupTabIDs.contains)
        let capturedBoundSessionIDByTabID = Dictionary(
            uniqueKeysWithValues: orderedRuntimeCleanupTabIDs.map { ($0, boundSessionID(for: $0)) }
        )
        for tabID in orderedRuntimeCleanupTabIDs where w25_tabSessionSnapshotsByTabID[tabID] != nil || sessions[tabID] != nil {
            w25_removeSessionMirrorOnly(tabID: tabID)
            // Tab removal drops that tab's ephemeral presentation state (§4.1).
            transcriptRestoration.removeTab(tabID)
            removePendingUIRefresh(for: tabID)
        }
        // Drop any sidebar attention / observed run-state for tabs that are
        // going away so we don't leave dangling entries referring to dead IDs.
        if workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID {
            cleanupSidebarRunAttention(tabIDs: runtimeCleanupTabIDs)
        }
        let teardownObserver: (@Sendable (UUID) async -> Void)? = {
            #if DEBUG
                if let observer = test_composeTabRemovalTeardownObserver {
                    return { tabID in await observer(tabID) }
                }
            #endif
            return nil
        }()
        for tabID in orderedRuntimeCleanupTabIDs {
            let boundID = capturedBoundSessionIDByTabID[tabID] ?? nil
            let stillAbsentOnRuntime = await runtimeHost.w25_cleanupRemovedComposeTab(
                tabID: tabID,
                boundSessionID: boundID,
                reason: reason,
                approvalStore: applyEditsApprovalStore,
                teardownObserver: teardownObserver,
                releaseWorktreeOwnership: { [weak self] resolvedID in
                    guard let self else { return }
                    await releaseSessionWorktreeOwnership(sessionID: resolvedID)
                }
            )
            let currentRemovalWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID })
            let projectionStillRemoved = currentRemovalWorkspace.map { workspace in
                switch reason {
                case .stash:
                    !workspace.composeTabs.contains(where: { $0.id == tabID })
                case .close, .deleteStashed:
                    tabIsRemoved(tabID, from: workspace)
                }
            } ?? false
            let tabCleanupIsStillOwned = stillAbsentOnRuntime && sessions[tabID] == nil
                && (workspaceManager == nil || projectionStillRemoved)
            if tabCleanupIsStillOwned, tabsWithActiveAgentRun.contains(tabID) {
                tabsWithActiveAgentRun.remove(tabID)
            }
            if reason != .stash,
               workspaceManager == nil || workspaceManager?.activeWorkspaceID == workspaceID,
               tabCleanupIsStillOwned
            {
                removeSessionIndex(forTabID: tabID)
                tabDraftText.removeValue(forKey: tabID)
                sessionIndexStore.removeSortDate(forTabID: tabID)
            }
            #if DEBUG
                perfRecorder.markSidebarDeleteAgentCleanupComplete(
                    tabID: tabID,
                    source: "AgentModeViewModel.handleComposeTabsDidRemove",
                    fields: ["reason": String(describing: reason)]
                )
            #endif
        }
        if reason != .stash {
            let durableWorkspace = workspaceManager?.workspaces.first(where: { $0.id == workspaceID }) ?? removalWorkspace
            if let durableWorkspace {
                let durableTabIDs = Set(tabIDs.filter { tabID in
                    tabIsRemoved(tabID, from: durableWorkspace) && sessions[tabID] == nil
                })
                let unsettledTabIDs = tabIDs.subtracting(durableTabIDs)
                issues.append(contentsOf: unsettledTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The chat was recreated before durable cleanup."
                    )
                })
                durableTabIDs.forEach { runtimeHost.w25CurrentUnsentTextStore.discard($0, in: workspaceID) }
                let failures = await agentSessionsBatchDeleter(durableTabIDs, durableWorkspace)
                for tabID in failures.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
                    guard let failure = failures[tabID] else { continue }
                    print("[AgentModeVM] Failed to delete removed session data for \(tabID): \(failure)")
                    issues.append(.init(
                        tabID: tabID,
                        reason: reason,
                        message: failure.localizedDescription
                    ))
                }
            } else {
                issues.append(contentsOf: orderedTabIDs.map { tabID in
                    .init(
                        tabID: tabID,
                        reason: reason,
                        message: "The owning workspace is no longer available for durable cleanup."
                    )
                })
            }
        }
        #if DEBUG
            AgentTranscriptDebugInstrumentation.removeRefreshInputSignatures(for: tabIDs)
        #endif
        return issues
    }

    // MARK: - Persistence

    private typealias SessionCreationSave = AgentSessionCreationSave

    func publishSessionSave(tabID: UUID, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        let agentSession = receipt.payload
        let sessionID = agentSession.id
        let sessionName = agentSession.name
        let lastUserMessageAt = agentSession.lastUserMessageAt
        if receipt.acknowledgedCreation, currentTabID == tabID {
            // A zero-link new session needs a repaint at its configured-save boundary.
            syncStatusPillsUIStateIfMonitorStale()
        }
        if let lastUserMessageAt {
            sessionIndexStore.setSortDate(lastUserMessageAt, forTabID: tabID)
        } else {
            sessionIndexStore.removeSortDate(forTabID: tabID)
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: tabID,
            name: sessionName,
            lastUserMessageAt: lastUserMessageAt,
            savedAt: agentSession.savedAt,
            lastRunStateRaw: agentSession.lastRunState,
            itemCount: canonicalItemCount,
            agentKindRaw: agentSession.agentKind,
            agentModelRaw: agentSession.agentModel,
            agentReasoningEffortRaw: agentSession.agentReasoningEffort,
            acpModelParameterSelections: agentSession.acpModelParameterSelections,
            autoEditEnabled: agentSession.autoEditEnabled,
            autoWakeOnOversightUpdates: agentSession.autoWakeOnOversightUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: agentSession.agentSessionLinkAutoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: agentSession.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: agentSession.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: agentSession.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: agentSession.periodicIdleWakeIntervalSeconds,
            parentSessionID: agentSession.parentSessionID,
            createdByOverseerSessionID: agentSession.createdByOverseerSessionID,
            organizationalParentID: agentSession.organizationalParentID,
            delegationScopeID: agentSession.delegationScopeID,
            isMCPOriginated: agentSession.isMCPOriginated,
            worktreeBindingSummaries: agentSession.worktreeBindings.worktreeBindingSummaries,
            activeWorktreeMergeSummaries: agentSession.worktreeMergeOperations.activeWorktreeMergeSummaries,
            originWorkflowID: agentSession.originWorkflowID,
            originWorkflowDisplayName: agentSession.originWorkflowDisplayName,
            lastRunStartedAt: agentSession.lastRunStartedAt
        )
    }

    func publishSessionSave(_ session: TabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        guard let tabID = w25_tabID(for: session) else { return }
        publishSessionSave(tabID: tabID, receipt: receipt, canonicalItemCount: canonicalItemCount)
    }

    func persistCurrentSession() {
        guard !suppressesAgentSessionPersistence else { return }
        guard let tabID = currentTabID else { return }
        let requestID = UUID()
        let inputs = w25_captureWorkspaceInputs()
        workspaceSaveFlushTasks[requestID] = Task {
            defer { workspaceSaveFlushTasks.removeValue(forKey: requestID) }
            await runtimeHost.w25_updateWorkspaceInputs(inputs)
            await runtimeHost.w25_flushSave(tabID: tabID)
        }
    }
}

// MARK: - AgentWorkspaceSessionIndexStoreDelegate

@MainActor
extension AgentModeViewModel: AgentWorkspaceSessionIndexStoreDelegate {
    var activeWorkspaceIDForSessionIndexOwnership: UUID? {
        #if DEBUG
            if let test_activeWorkspaceIDForSessionIndexOverride {
                return test_activeWorkspaceIDForSessionIndexOverride
            }
        #endif
        return workspaceManager?.activeWorkspaceID ?? lastKnownWorkspaceSnapshot?.id
    }

    var activeWorkspaceIDForWorkspaceUnloadValidation: UUID? {
        workspaceManager?.activeWorkspaceID
    }

    var enforcesActiveWorkspaceIDForSessionIndexOwnership: Bool {
        #if DEBUG
            if test_activeWorkspaceIDForSessionIndexOverride != nil {
                return true
            }
        #endif
        return workspaceManager != nil
    }

    func makeSidebarRestoreBaseline(
        for workspace: WorkspaceModel,
        owner: SessionIndexOwner,
        now: Date,
        calendar: Calendar
    ) -> AgentSidebarRestoreBaseline {
        AgentModeSidebarSessionBuilder.makeRestoreBaseline(
            for: persistedSidebarTabs(for: workspace),
            owner: owner,
            now: now,
            calendar: calendar
        )
    }

    func sessionIndexStore(
        _ store: AgentWorkspaceSessionIndexStore,
        didChangeStateWithReason reason: SessionIndexStateChangeReason
    ) {
        switch reason {
        case .sessionIndex:
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sessionMetadata:
            syncSidebarUIState(refresh: true, reason: .sessionIndex)
        case .sortDates:
            syncSidebarUIState(refresh: true, reason: .sortDates)
        case .sessionList:
            syncSidebarUIState(refresh: true, reason: .sessionList)
        case .restoreProjection:
            #if DEBUG
                restorePerfRecorder.event(
                    "sidebarRestore.projectionChanged",
                    fields: [
                        "windowID": "\(windowID)",
                        "baselineReleased": "\(store.sidebarRestoreBaseline == nil)",
                        "ready": "\(store.sessionListCacheReady)"
                    ]
                )
            #endif
            rebuildAgentSessionLinkSubagentCensus()
            syncSidebarUIState(refresh: true, reason: .restoreProjection)
        }
    }
}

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

    func installRuntimeSessionAsync(_ session: TabSession) async {
        await w25_sessionMutationTailTask?.value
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
