import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    /// Single read-only value adapter for status-pill projections; ready for `AgentSessionDirectory`.
    func statusPillsSessionSnapshot(for tabID: UUID?) -> AgentStatusPillsSessionSnapshot? {
        tabID.flatMap { sessions[$0] }.map(AgentStatusPillsUIStore.sessionSnapshot(for:))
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
        guard let session = activeSession, !runtimeSessionStore.isRetiring else { return }
        guard AgentCodexWindowProps(session) == target else {
            ui.statusPills.update(makeStatusPillsSnapshot())
            return
        }
        guard !target.isBusy, !session.terminalCommitInProgress, !session.isComposerSubmissionInFlight,
              !codexCoordinator.hasCodexStartupClaim(for: session),
              session.codexContextWindowSelectionRaw != selection?.rawValue else { return }
        session.codexContextWindowSelection = selection
        codexCoordinator.retireIdleControllerForWindowChange(session)
        session.isDirty = true
        persistenceRuntime.scheduleSave(for: session)
        ui.statusPills.update(makeStatusPillsSnapshot())
    }

    private func keepAlivePillProps(
        snapshot: AgentStatusPillsSessionSnapshot?,
        endpoint: DomainAgentSessionLinkEndpointIdentity?
    ) -> AgentKeepAlivePillProps? {
        // The monitor already resolved the exact endpoint for this snapshot. Read local readiness
        // and preferences only; the checkbox and picker re-admit the writer on mutation.
        guard let snapshot, let endpoint, snapshot.permitsBoundOperationAndSave,
              !runtimeSessionStore.isRetiring,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: endpoint.sessionID)
        else { return nil }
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
            snapshot: session.map(AgentStatusPillsUIStore.sessionSnapshot(for:))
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
              isEligibleForInitialStartLocation(tabID: tabID, session: sessions[tabID])
        else {
            return
        }
        let session = session(for: tabID)
        guard !session.isPreparingInitialWorktree,
              session.pendingInitialStartLocation != selection
        else {
            return
        }
        session.pendingInitialStartLocation = selection
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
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
