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
        let sessionDescriptorChanged = PassthroughSubject<Void, Never>()

        fileprivate(set) var host: AgentSessionRuntimeHost {
            didSet {
                let updated = host
                hostLock.withLock { $0 = updated }
                sessionDescriptorChanged.send(())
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

    /// The old host keeps the composer's text until the new one is there, or for good if the adoption gives up.
    private func expectUnsentText(of workspace: WorkspaceModel?, from previous: AgentSessionRuntimeHost? = nil) {
        // A tab can have been added since the switch.
        let workspace = workspace.map { workspaceManager?.workspace(withID: $0.id) ?? $0 }
        let tabIDs = Set(workspace?.composeTabs.map(\.id) ?? []), workspaceID = workspace?.id
        let location = workspace.flatMap {
            $0.isEphemeral || suppressesAgentSessionPersistence
                ? nil : WorkspaceSessionLocation($0, root: AgentSessionDataService.defaultWorkspaceRootURL())
        }
        let installing = workspaceAdoptionState.installWaiters?.workspaceID
        // The waiting editor stays live across the host change. Keep its latest text visible until the queue catches up.
        let transfer = previous.map { source in
            tabIDs.compactMap { id -> (UUID, AgentSessionDraftRuntime.DraftSnapshotPayload)? in
                let draft = source.w25CachedDraftState(for: id).snapshot
                guard !draft.text.isEmpty, source.w25_liveSession(for: id) == nil else { return nil }
                runtimeHost.w25SetOptimisticDraft(draft, for: id)
                return (id, draft)
            }
        } ?? []
        runtimeHost.w25EnqueueDraftOp { host in
            previous?.w25DrainPendingDraftOps()
            host.scope.drafts.expect(tabIDs: tabIDs, of: workspaceID, keeping: installing, from: previous?.scope.drafts, locate: { location })
            transfer.forEach { host.w25ClearOptimisticDraft(ifMatching: $0.1, for: $0.0) }
        }
    }

    /// For a tab that is added while its workspace is loading or can't be opened.
    func expectUnsentTextInLoadingWorkspace() {
        guard let workspace = workspaceManager?.activeWorkspace, workspaceAdoption?.owner.workspaceID == workspace.id else { return }
        expectUnsentText(of: workspace)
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
            expectUnsentText(of: workspace)
            await withCheckedContinuation { workspaceAdoptionState.installWaiters?.continuations.append($0) }
            guard sessionIndexStore.isOwnerCurrent(owner) else { return }
        }
        let outgoing = runtimeHost
        expectUnsentText(of: workspace)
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
        // The destination must still admit the move after the outgoing editor drains.
        guard adoptionIsCurrent() else {
            abandonPreparedDestination()
            settleRefusedDestination("destination changed before its host was installed")
            return
        }
        if preservesOrigin { detachRunPresentation() }
        if let destination {
            workspaceAdoptionState.installWaiters = (workspace?.id, [])
            defer {
                let waiters = workspaceAdoptionState.installWaiters?.continuations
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
            let movedWorkspace = workspace.map { workspaceManager?.workspace(withID: $0.id) ?? $0 }
            guard let adoptedSnapshot = await destination.w25_adoptDestinationHost(
                movedDrafts: movedDrafts,
                of: Set(movedWorkspace?.composeTabs.map(\.id) ?? []),
                from: outgoing,
                owner: owner,
                sessionIndexStore: sessionIndexStore,
                inputs: w25_captureWorkspaceInputs(),
                callbacks: w25_makeHostPresentationCallbacks(for: destination)
            ) else {
                abandonPreparedDestination()
                settleRefusedDestination("destination retired before installation")
                return
            }
            let typedDrafts = movedDrafts == nil ? [:] : draftTextsToMove()
            workspaceHostBinding.host = destination
            if destination !== outgoing, let waiting = workspaceManager?.activeWorkspace, waiting.id != workspace?.id {
                expectUnsentText(of: waiting, from: outgoing)
            } else if destination !== outgoing, workspaceAdoption?.owner != owner {
                outgoing.w25EnqueueDraftOp { $0.scope.drafts.releaseIncomingDrafts(keeping: owner.workspaceID) }
            }
            w25_applyBootstrapSnapshot(adoptedSnapshot)
            if let movedDrafts {
                let tabIDs = Set(movedDrafts.keys).union(typedDrafts.keys)
                for tabID in tabIDs {
                    // The tab may be closed by now. That says nothing about text that was moved.
                    let cached = outgoing.w25CachedDraftText(for: tabID)
                    let moved = movedDrafts[tabID] ?? "", typed = cached.isEmpty ? typedDrafts[tabID] ?? "" : cached
                    guard typed != moved else { continue }
                    destination.w25ReplaceMovedText(moved, with: typed, tabID: tabID)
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
        let workspace = workspaceManager?.activeWorkspace ?? lastKnownWorkspaceSnapshot
        let name = promptManager?.currentComposeTabs.first { $0.id == tabID }?.name
            ?? workspace?.composeTabs.first { $0.id == tabID }?.name
        workspaceSaveFlushTasks[requestID] = Task { [runtimeHost, isRestoringState] in
            defer { workspaceSaveFlushTasks.removeValue(forKey: requestID) }
            await runtimeHost.w25_flushSave(tabID: tabID, workspace: workspace, name: name, restoring: isRestoringState)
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
        case .sessionIndex, .sessionMetadata, .restoreProjection:
            workspaceHostBinding.sessionDescriptorChanged.send(())
        case .sortDates, .sessionList:
            break
        }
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
