import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    private func overlayLiveMirror(
        _ base: AgentStatusPillsSessionSnapshot,
        mirror: AgentTabSession.LiveProjectionMirror
    ) -> AgentStatusPillsSessionSnapshot {
        AgentStatusPillsSessionSnapshot(
            tabID: base.tabID,
            sessionIdentity: base.sessionIdentity,
            activeAgentSessionID: mirror.activeAgentSessionID,
            activeRunID: base.activeRunID,
            persistentSessionBindingIdentity: mirror.persistentBinding,
            selectedWorkflow: base.selectedWorkflow,
            selectedAgent: mirror.selectedAgent,
            runState: mirror.runState,
            autoEditEnabled: base.autoEditEnabled,
            hasLoadedPersistedState: mirror.hasLoadedPersistedState,
            operationAdmissionFailureMessage: mirror.operationAdmissionFailureMessage,
            codexContextWindowSelection: base.codexContextWindowSelection,
            permitsBoundOperationAndSave: mirror.permitsBoundOperationAndSave,
            periodicIdleWakeEnabled: mirror.periodicIdleWakeEnabled,
            periodicIdleWakeRequiresOversight: mirror.periodicIdleWakeEnabled && !mirror.periodicIdleWakeAllowsStandalone,
            periodicIdleWakeIntervalSeconds: mirror.periodicIdleWakeIntervalSeconds,
            isPreparingInitialWorktree: mirror.isPreparingInitialWorktree,
            pendingInitialStartLocation: mirror.pendingInitialStartLocation,
            executionLocationFailure: mirror.executionLocationFailure,
            defersProviderLockUntilSend: mirror.defersProviderLockUntilSend,
            hasPendingHandoffPayload: mirror.hasPendingHandoffPayload,
            hasSentFirstMessage: mirror.hasSentFirstMessage,
            hasWorktreeBindings: !mirror.worktreeBindings.isEmpty,
            isChangingExecutionLocation: mirror.isChangingExecutionLocation,
            isMCPControlledOrOriginated: mirror.isMCPOriginated || mirror.isMCPControlled,
            parentSessionID: mirror.parentSessionID,
            hasEmptyIdleExecutionLocation: mirror.hasEmptyIdleExecutionLocation
        )
    }

    func isCurrentSession(_ snapshot: AgentStatusPillsSessionSnapshot) -> Bool {
        guard let session = sessions[snapshot.tabID], ObjectIdentifier(session) == snapshot.sessionIdentity,
              runtimeHost.w25_liveSession(for: snapshot.tabID) === session,
              !runtimeHost.scope.isPendingRemoval(session)
        else { return false }
        if let mirror = session.liveProjectionMirror() {
            return mirror.persistentBinding == snapshot.persistentSessionBindingIdentity
        }
        return true
    }

    /// Single read-only value adapter for status-pill projections backed by cached snapshots and `AgentSessionDirectory`.
    func statusPillsSessionSnapshot(for tabID: UUID?) -> AgentStatusPillsSessionSnapshot? {
        guard let tabID else { return nil }
        let liveSession = sessions[tabID] ?? runtimeHost.w25_liveSession(for: tabID)
        let mirror = liveSession?.liveProjectionMirror()
        if let cached = ui.statusPills.cachedSessionSnapshot(for: tabID) {
            return mirror.map { overlayLiveMirror(cached, mirror: $0) } ?? cached
        }
        guard let session = liveSession else { return nil }
        if let entry = w25DirectoryEntry(forTabID: tabID, flush: true) {
            let base = AgentStatusPillsSessionSnapshot(directoryEntry: entry, sessionIdentity: ObjectIdentifier(session))
            return mirror.map { overlayLiveMirror(base, mirror: $0) } ?? base
        }
        let host = runtimeHost
        Task { [weak self] in
            guard let snapshot = await host.w25StatusPillsSessionSnapshot(tabID: tabID),
                  let self,
                  runtimeHost === host, isCurrentSession(snapshot)
            else { return }
            let previous = ui.statusPills.cachedSessionSnapshot(for: tabID)
            ui.statusPills.cacheSessionSnapshot(snapshot, for: tabID)
            if previous != snapshot, currentTabID == tabID, !isActiveUISyncSuppressed {
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
        let fallback = AgentStatusPillsSessionSnapshot(
            tabID: tabID,
            sessionIdentity: ObjectIdentifier(session),
            activeAgentSessionID: workspaceManager?.activeAgentSessionID(forTabID: tabID),
            selectedWorkflow: tabID == currentTabID ? selectedWorkflow : nil,
            selectedAgent: tabID == currentTabID ? selectedAgent : .claudeCode,
            runState: tabID == currentTabID ? runState : .idle,
            autoEditEnabled: tabID == currentTabID ? autoEditEnabled : false
        )
        return mirror.map { overlayLiveMirror(fallback, mirror: $0) } ?? fallback
    }

    func makeStatusPillsSnapshot(subject: AgentComposerSubject = .currentTab) -> AgentStatusPillsSnapshot {
        let currentTabID: UUID? = if case let .tab(id) = subject { id } else { self.currentTabID }
        let sessionSnapshot = statusPillsSessionSnapshot(for: currentTabID)
        let current = subject.isCurrent
        let monitor = currentMonitorPillProps(tabID: currentTabID)
        #if DEBUG
            test_statusPillsSnapshotBuildCount += 1
        #endif
        return AgentStatusPillsSnapshot(
            currentTabID: currentTabID,
            selectedWorkflow: current ? selectedWorkflow : sessionSnapshot?.selectedWorkflow,
            stagedSlashCommand: stagedSlashCommandProps(tabID: currentTabID),
            selectedAgent: current ? selectedAgent : (sessionSnapshot?.selectedAgent ?? .claudeCode),
            runState: current ? runState : (sessionSnapshot?.runState ?? .idle),
            autoEditEnabled: current ? autoEditEnabled : (sessionSnapshot?.autoEditEnabled ?? false),
            interviewFirst: current ? interviewFirst : false,
            executionLocation: executionLocationProps(tabID: currentTabID, sessionSnapshot: sessionSnapshot),
            activeAgentSessionID: sessionSnapshot?.activeAgentSessionID,
            activeRunID: sessionSnapshot?.activeRunID,
            monitor: monitor,
            codexWindow: current && selectedAgent == .codexExec
                ? sessionSnapshot.flatMap { AgentCodexWindowProps(snapshot: $0) }
                : nil,
            keepAlive: keepAlivePillProps(snapshot: sessionSnapshot, endpoint: monitor.endpoint)
        )
    }

    func setCodexContextWindow(_ selection: CodexContextWindowPreferences.Selection?, for target: AgentCodexWindowProps) {
        // A menu can outlive a tab switch or the start of a turn.
        guard let tabID = currentTabID, sessions[tabID] != nil else { return }
        if let currentSnapshot = statusPillsSessionSnapshot(for: tabID),
           AgentCodexWindowProps(snapshot: currentSnapshot) != target
        {
            ui.statusPills.update(makeStatusPillsSnapshot())
            return
        }
        guard !target.isBusy else { return }
        let host = runtimeHost
        Task { [weak self] in
            let (_, updatedSnapshot) = await host.w25SetCodexContextWindow(
                selection,
                for: target,
                activeTabID: tabID
            )
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            if let updatedSnapshot {
                guard isCurrentSession(updatedSnapshot) else { return }
                ui.statusPills.cacheSessionSnapshot(updatedSnapshot, for: tabID)
            }
            if currentTabID == tabID {
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
    }

    private func keepAlivePillProps(
        snapshot: AgentStatusPillsSessionSnapshot?,
        endpoint: DomainAgentSessionLinkEndpointIdentity?
    ) -> AgentKeepAlivePillProps? {
        // The monitor already resolved the exact endpoint for this snapshot. Read local readiness
        // and preferences only; the checkbox and picker re-admit the writer on mutation.
        guard let snapshot, let endpoint, snapshot.permitsBoundOperationAndSave else { return nil }
        _ = sessionDirectory.flushPendingBatch()
        if let entry = sessionDirectory.uniqueEntry(forSessionID: endpoint.sessionID, workspaceID: endpoint.workspaceID) {
            guard !entry.isRetiring, entry.isUniqueLiveWriter else { return nil }
        } else if let localEntry = w25DirectoryEntry(forTabID: snapshot.tabID) {
            guard !localEntry.isRetiring else { return nil }
        }
        return .init(
            endpoint: endpoint,
            enabled: snapshot.periodicIdleWakeEnabled,
            requiresOversight: snapshot.periodicIdleWakeRequiresOversight,
            intervalSeconds: snapshot.periodicIdleWakeIntervalSeconds
        )
    }

    /// Preserve notify-time monitor freshness without rebuilding for unrelated endpoint updates.
    /// The link-projection publisher calls this on every mutation, and most mutations leave the
    /// pills untouched.
    func syncStatusPillsUIStateIfMonitorStale() {
        let published = ui.statusPills.snapshot
        guard published.currentTabID == currentTabID else {
            ui.statusPills.update(makeStatusPillsSnapshot())
            return
        }
        let monitor = currentMonitorPillProps()
        let sessionSnapshot = statusPillsSessionSnapshot(for: currentTabID)
        if published.monitor != monitor || published.keepAlive != keepAlivePillProps(snapshot: sessionSnapshot, endpoint: monitor.endpoint) {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
    }

    /// Persistent projection for the primary execution root. The initial intent
    /// remains deferred until first send; committed bindings remain visible afterward.
    func executionLocationProps(tabID: UUID?) -> AgentExecutionLocationProps? {
        executionLocationProps(tabID: tabID, sessionSnapshot: statusPillsSessionSnapshot(for: tabID))
    }

    private func executionLocationProps(
        tabID: UUID?,
        sessionSnapshot: AgentStatusPillsSessionSnapshot?
    ) -> AgentExecutionLocationProps? {
        guard let tabID,
              workspaceManager == nil || workspaceManager?.activeWorkspace != nil
        else {
            return nil
        }

        if isEligibleForInitialStartLocation(tabID: tabID, snapshot: sessionSnapshot) {
            let busy = sessionSnapshot?.isPreparingInitialWorktree == true
            return AgentExecutionLocationProps(
                tabID: tabID,
                selection: sessionSnapshot?.pendingInitialStartLocation ?? .local,
                indicator: nil,
                isInitialSelection: true,
                isEnabled: !busy,
                isOperationInProgress: busy,
                requiresActiveRunConfirmation: false,
                disabledReason: sessionSnapshot?.executionLocationFailure ?? (busy ? "Preparing the selected worktree…" : nil)
            )
        }

        guard let sessionSnapshot,
              hasLinkedAgentSession(for: tabID) || sessionSnapshot.hasSentFirstMessage || sessionSnapshot.hasWorktreeBindings
        else {
            return nil
        }
        let indicator = primaryExecutionWorktreeIndicator(forTabID: tabID)
        let selection: InitialStartLocation = indicator.map { indicator in
            .existingWorktree(
                AgentExecutionWorktreeSelection(
                    repositoryID: indicator.repositoryID,
                    repoKey: "",
                    worktreeID: indicator.worktreeID,
                    path: indicator.worktreeRootPath,
                    name: indicator.worktreeName,
                    branch: indicator.branch,
                    head: nil,
                    isDetached: indicator.branch == nil,
                    label: indicator.label,
                    colorHex: indicator.colorHex,
                    isLocked: false,
                    lockReason: nil,
                    isPrunable: !indicator.isAvailable,
                    prunableReason: indicator.isAvailable ? nil : indicator.tooltipText
                )
            )
        } ?? .local
        let busy = sessionSnapshot.isChangingExecutionLocation
        let disabledReason = executionLocationMutationDisabledReason(for: sessionSnapshot)
        return AgentExecutionLocationProps(
            tabID: tabID,
            selection: selection,
            indicator: indicator,
            isInitialSelection: false,
            isEnabled: disabledReason == nil && !busy,
            isOperationInProgress: busy,
            requiresActiveRunConfirmation: sessionSnapshot.runState.isActive,
            disabledReason: busy ? "Changing execution location…" : disabledReason
        )
    }

    /// Initial-only compatibility shim used by the guarded first-send contract.
    func initialStartLocationProps(tabID: UUID?) -> AgentExecutionLocationProps? {
        guard let props = executionLocationProps(tabID: tabID), props.isInitialSelection else { return nil }
        return props
    }

    func isEligibleForInitialStartLocation(tabID: UUID, session: TabSession?) -> Bool {
        isEligibleForInitialStartLocation(
            tabID: tabID,
            snapshot: session == nil ? nil : statusPillsSessionSnapshot(for: tabID)
        )
    }

    func isEligibleForInitialStartLocation(tabID: UUID, snapshot: AgentStatusPillsSessionSnapshot?) -> Bool {
        guard workspaceManager == nil || workspaceManager?.activeWorkspace != nil else {
            return false
        }
        guard let snapshot else { return !hasLinkedAgentSession(for: tabID) }
        guard !hasLinkedAgentSession(for: tabID) || snapshot.hasLoadedPersistedState else { return false }
        return !snapshot.isMCPControlledOrOriginated
            && snapshot.parentSessionID == nil
            && !snapshot.hasPendingHandoffPayload
            && snapshot.hasEmptyIdleExecutionLocation
    }

    private func executionLocationMutationDisabledReason(for snapshot: AgentStatusPillsSessionSnapshot) -> String? {
        if let failure = snapshot.executionLocationFailure {
            return failure
        }
        if !snapshot.hasLoadedPersistedState {
            return "Load this thread before changing its execution location."
        }
        if snapshot.isMCPControlledOrOriginated || snapshot.parentSessionID != nil {
            return "Execution location is managed by the parent or MCP run."
        }
        if snapshot.defersProviderLockUntilSend {
            return "Send or clear the pending handoff before changing location."
        }
        return nil
    }

    func selectInitialStartLocation(_ selection: InitialStartLocation, for tabID: UUID) {
        guard tabID == currentTabID,
              isEligibleForInitialStartLocation(tabID: tabID, snapshot: statusPillsSessionSnapshot(for: tabID))
        else {
            return
        }
        if let snapshot = statusPillsSessionSnapshot(for: tabID) {
            guard !snapshot.isPreparingInitialWorktree,
                  snapshot.pendingInitialStartLocation != selection
            else {
                return
            }
        }
        let host = runtimeHost
        let previousTask = w25_pendingInitialStartLocationTasks[tabID]?.task
        let id = UUID()
        let task = Task { [weak self] in
            defer {
                if self?.w25_pendingInitialStartLocationTasks[tabID]?.id == id {
                    self?.w25_pendingInitialStartLocationTasks[tabID] = nil
                }
            }
            await previousTask?.value
            _ = await self?.session(for: tabID)
            let (changed, updatedSnapshot) = await host.w25SelectInitialStartLocation(selection, tabID: tabID)
            guard let self, ObjectIdentifier(runtimeHost) == ObjectIdentifier(host) else { return }
            if let updatedSnapshot {
                guard isCurrentSession(updatedSnapshot) else { return }
                ui.statusPills.cacheSessionSnapshot(updatedSnapshot, for: tabID)
            }
            if changed {
                syncComposerUIState(tabID: tabID)
                ui.statusPills.update(makeStatusPillsSnapshot())
            }
        }
        w25_pendingInitialStartLocationTasks[tabID] = (id, task)
    }

    func w25_awaitPendingInitialStartLocation(for tabID: UUID?) async {
        guard let tabID, let task = w25_pendingInitialStartLocationTasks[tabID]?.task else { return }
        await task.value
    }

    func setInterviewFirst(_ enabled: Bool) {
        guard interviewFirst != enabled else { return }
        interviewFirst = enabled
        ui.statusPills.update(makeStatusPillsSnapshot())
    }

    func toggleInterviewFirst() {
        setInterviewFirst(!interviewFirst)
    }
}
