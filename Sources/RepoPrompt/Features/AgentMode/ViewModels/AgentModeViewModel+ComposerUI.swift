import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptInstrumentation
import RepoPromptSettingsCore

extension AgentModeViewModel {
    /// Refresh only for registry lifecycle mutations, keeping process scans out of rendering.
    func refreshOracleBackgroundCancelTarget(owner: OracleBackgroundInvocationRegistry.Owner) {
        let host = runtimeHost
        let registry = oracleBackgroundRegistry
        let epoch = !registry.admissionIsClosedSnapshot(for: owner) && registry.hasLiveOwnerSnapshot(owner)
            ? registry.awarenessVersionSnapshot(for: owner).epoch : nil
        guard oracleBackgroundLiveEpochs[owner] != epoch else { return }
        // Publish the registry epoch immediately; the actor hop only gates the UI refresh.
        oracleBackgroundLiveEpochs[owner] = epoch
        if epoch == nil {
            if owner.binding.tabID == currentTabID { syncComposerUIState(tabID: owner.binding.tabID) }
            return
        }
        Task { [weak self] in
            let sessionOwnsWork = await host.w25SessionOwnsOracleBackground(
                tabID: owner.binding.tabID, sessionID: owner.binding.sessionID, bindingGeneration: owner.binding.generation,
                workspaceID: owner.workspaceID, bindingWorkspaceID: owner.binding.workspaceID
            )
            guard let self, runtimeHost === host, oracleBackgroundLiveEpochs[owner] == epoch else { return }
            if !sessionOwnsWork { oracleBackgroundLiveEpochs[owner] = nil }
            if owner.binding.tabID == currentTabID { syncComposerUIState(tabID: owner.binding.tabID) }
        }
    }

    func composerOracleBackgroundCancelTarget(tabID: UUID?) -> OracleBackgroundCancelTarget? {
        guard let tabID,
              let snapshot = runtimeHost.w25_cachedTabSnapshot(for: tabID),
              !snapshot.runState.isActive,
              snapshot.activeRunAttemptID == nil,
              !snapshot.bindingTransitionInProgress,
              let owner = snapshot.oracleBackgroundOwner,
              snapshot.persistentBinding == owner.binding,
              workspaceManager?.activeWorkspaceID == owner.workspaceID,
              let epoch = oracleBackgroundLiveEpochs[owner],
              isOracleBackgroundEpochCurrent(owner: owner, epoch: epoch)
        else { return nil }
        return .init(
            owner: owner,
            epoch: epoch,
            session: sessions[tabID],
            parentTerminalCommitID: snapshot.lastTerminalCommitID
        )
    }

    private func isOracleBackgroundEpochCurrent(owner: OracleBackgroundInvocationRegistry.Owner, epoch: UUID) -> Bool {
        !oracleBackgroundRegistry.admissionIsClosedSnapshot(for: owner)
            && oracleBackgroundRegistry.hasLiveOwnerSnapshot(owner)
            && oracleBackgroundRegistry.awarenessVersionSnapshot(for: owner).epoch == epoch
    }

    @discardableResult
    func cancelOracleBackground(target: OracleBackgroundCancelTarget) async -> Bool {
        guard let session = target.session else { return false }
        let host = runtimeHost
        let cancelled = await host.w25CancelOracleBackground(
            .init(
                owner: target.owner,
                epoch: target.epoch,
                sessionIdentity: ObjectIdentifier(session),
                parentTerminalCommitID: target.parentTerminalCommitID
            )
        ) { [weak self] target in
            await self?.w25IsOracleBackgroundTargetCurrent(target, host: host) == true
        }
        if cancelled {
            refreshOracleBackgroundCancelTarget(owner: target.owner)
            if target.owner.binding.tabID == currentTabID {
                syncComposerUIState(tabID: target.owner.binding.tabID)
            }
        }
        return cancelled
    }

    private func w25IsOracleBackgroundTargetCurrent(
        _ target: AgentSessionRuntimeHost.W25OracleBackgroundTarget, host: AgentSessionRuntimeHost
    ) -> Bool {
        let owner = target.owner
        guard runtimeHost === host, workspaceManager?.activeWorkspaceID == target.workspaceID,
              oracleBackgroundLiveEpochs[owner] == target.epoch else { return false }
        return isOracleBackgroundEpochCurrent(owner: owner, epoch: target.epoch)
    }

    /// The guarded target behind the composer Stop button; `nil` when there is nothing to stop.
    func composerRunCancelTarget(tabID: UUID?) -> AgentRunCancelTarget? {
        tabID.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0)?.runCancelTarget }
    }

    func composerSessionSnapshot(for tabID: UUID, session explicitSession: TabSession? = nil) -> AgentComposerSessionSnapshot? {
        let resolvedTabID = explicitSession?.tabID ?? tabID
        return w25_liveTabSnapshot(for: resolvedTabID, session: explicitSession)?.composerSessionSnapshot
    }

    func makeComposerProps(tabID: UUID? = nil) -> AgentComposerProps {
        AgentComposerProjection.props(vm: self, subject: .currentTab, tabID: tabID)
    }

    /// Pure presentation: no companion lookup, configuration IO, or permission probing.
    func computerUseComposerProps(session: AgentTabSession?) -> AgentComputerUseComposerProps {
        computerUseComposerProps(snapshot: session.flatMap { composerSessionSnapshot(for: $0.tabID) })
    }

    func computerUseComposerProps(snapshot: AgentComposerSessionSnapshot?) -> AgentComputerUseComposerProps {
        guard let snapshot else { return .hidden }
        return AgentSessionRuntimeHost.w25ComputerUseComposerProps(
            isVisible: snapshot.selectedAgent == .codexExec && snapshot.parentSessionID == nil
                && snapshot.isOwnedByCurrentViewModel && !snapshot.bindingTransitionInProgress,
            isOn: snapshot.isCodexComputerUseArmed, isBusy: snapshot.isCodexComputerUseBusy
        )
    }

    func acpModelParameterControls(session: TabSession?, agent: AgentProviderKind? = nil, model: String? = nil) -> [AgentComposerModelParameterControlProps] {
        let snapshot = session.flatMap { runtimeHost.w25_cachedTabSnapshot(for: $0.tabID) }
        return AgentSessionRuntimeHost.w25ACPModelParameterControls(
            worktreeBindings: snapshot?.worktreeBindings,
            persistedSelections: snapshot?.acpModelParameterSelections ?? [],
            selectedAgent: agent ?? selectedAgent,
            selectedModelRaw: model ?? selectedModelRaw,
            openCodeModelParameterObservation: openCodeModelParameterObservation,
            fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func makeComposerSubmitTargetAsync(tabID: UUID?, session: TabSession?) async -> AgentComposerSubmitTarget? {
        let activationAllowsSubmission = refusedWorkspaceActivationOwner == nil
            && (canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption)
        guard let tabID, activationAllowsSubmission else { return nil }
        let carrierSessionID = explicitActiveSessionID(for: tabID)
        let targetTabID = session?.tabID ?? tabID
        if runtimeHost.w25_cachedTabSnapshot(for: targetTabID) == nil,
           session == nil,
           isAgentModeActive || canonicalWorkspaceHostPreparation == nil,
           carrierSessionID == nil
        {
            _ = await self.session(for: tabID)
        }
        _ = await runtimeHost.w25RefreshTabSnapshot(for: targetTabID, session: session)
        return makeComposerSubmitTarget(tabID: tabID, session: session)
    }

    /// `forEditor` still has a target while a provider switch holds the composer, because the editor's input joins the queue.
    func makeComposerSubmitTarget(tabID: UUID?, session: TabSession?, forEditor: Bool = false) -> AgentComposerSubmitTarget? {
        let activationAllowsSubmission = refusedWorkspaceActivationOwner == nil
            && (canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption)
        guard let tabID, activationAllowsSubmission else { return nil }
        let expectedInitialStartLocation = initialStartLocationProps(tabID: tabID)?.selection
        guard !workspaceSwitchInFlight || (expectedInitialStartLocation ?? .local) != .local else { return nil }
        let carrierSessionID = explicitActiveSessionID(for: tabID)
        let resolvedSession = session ?? sessions[tabID]
        if resolvedSession == nil,
           isAgentModeActive || canonicalWorkspaceHostPreparation == nil,
           carrierSessionID == nil
        {
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.session(for: tabID)
                syncComposerUIState(tabID: tabID)
            }
        }
        guard let resolvedSession,
              let snapshot = w25_liveTabSnapshot(for: resolvedSession.tabID, session: resolvedSession),
              snapshot.operationAdmissionFailureMessage == nil,
              !snapshot.isComposerSubmissionInFlight
              || forEditor && resolvedSession.liveProjectionMirror()?.providerSwitchHoldsComposer == true,
              !snapshot.isPreparingInitialWorktree,
              !snapshot.isChangingExecutionLocation
        else { return nil }
        let expectedSourceAgentSessionID = snapshot.activeAgentSessionID ?? carrierSessionID
        let route: AgentComposerSubmitTarget.Route
        let writerIdentity: AgentSessionRuntimeStore.WriterIdentity?
        if carrierSessionID != nil {
            guard expectedSourceAgentSessionID != nil,
                  let admitted = snapshot.admittedRestoredWriterIdentity
            else { return nil }
            writerIdentity = admitted
            route = .existingAgentSession
        } else {
            guard expectedSourceAgentSessionID == nil,
                  !snapshot.runState.isActive,
                  snapshot.activeRunID == nil,
                  snapshot.activeRunAttemptID == nil
            else { return nil }
            writerIdentity = nil
            route = .createAgentSessionFromSourceTab
        }
        guard !snapshot.runState.isActive || snapshot.activeRunID != nil else { return nil }
        return AgentComposerSubmitTarget(
            tabID: tabID,
            route: route,
            expectedSourceTabSessionIdentity: snapshot.sessionObjectID,
            expectedSourceAgentSessionID: expectedSourceAgentSessionID,
            expectedPersistentBindingIdentity: snapshot.persistentBinding,
            expectedBindingTransitionGeneration: snapshot.bindingTransitionGeneration,
            expectedRunState: snapshot.runState,
            expectedRunID: snapshot.activeRunID,
            expectedRunAttemptID: snapshot.activeRunAttemptID,
            expectedSubmissionToken: snapshot.composerSubmissionToken,
            expectedInitialStartLocation: expectedInitialStartLocation,
            expectedWriterIdentity: writerIdentity
        )
    }

    /// Single-authority explanation for why Send is currently unavailable for this tab.
    /// Read-only: never allocates or mutates a `TabSession`.
    func composerSubmitDisabledReason(tabID: UUID?, session: TabSession?) -> String? {
        composerSubmitDisabledReason(
            tabID: tabID,
            snapshot: tabID.flatMap { composerSessionSnapshot(for: $0, session: session) }
        )
    }

    func composerSubmitDisabledReason(tabID: UUID?, snapshot: AgentComposerSessionSnapshot?) -> String? {
        if refusedWorkspaceActivationOwner != nil {
            return Self.workspaceActivationFailureMessage
        }
        if canonicalWorkspaceHostPreparation != nil, isAwaitingWorkspaceAdoption {
            return "Wait for this workspace to finish loading."
        }
        guard let tabID else { return nil }
        let expectedInitialStartLocation = initialStartLocationProps(tabID: tabID)?.selection
        if workspaceSwitchInFlight, (expectedInitialStartLocation ?? .local) == .local {
            return "Wait for this workspace to finish loading."
        }
        if snapshot?.hasComposerStartCancellation == true {
            return nil
        }
        if let message = snapshot?.operationAdmissionFailureMessage {
            return message
        }
        if snapshot == nil, explicitActiveSessionID(for: tabID) != nil {
            return TabSession.loadingAdmissionFailureMessage
        }
        if snapshot?.isPreparingInitialWorktree == true {
            return "Wait for worktree preparation to finish."
        }
        if snapshot?.isChangingExecutionLocation == true {
            return "Wait for execution location changes to finish."
        }
        return nil
    }

    func syncComposerUIState(tabID: UUID? = nil) {
        #if DEBUG
            test_syncComposerCallCount += 1
        #endif
        reconcileOpenCodeModelParameterObservation()
        ui.composer.update(makeComposerProps(tabID: tabID))
    }

    func syncAllActiveUIState(tabID: UUID? = nil) {
        #if DEBUG
            perfRecorder.increment("ui.syncAllActiveUIState", tabID: tabID)
            perfRecorder.event("ui.syncAllActiveUIState", tabID: tabID)
        #endif
        syncComposerUIState(tabID: tabID)
        ui.statusPills.update(makeStatusPillsSnapshot())
        syncRuntimeMetricsUIState()
        // Sidebar revision should publish only on sidebar-relevant changes (session
        // list, sort, search, visible count). `syncSidebarUIState()` still republishes
        // the snapshot when those inputs differ; callers that truly need to force a
        // sidebar revision bump (e.g. sessions/sessionIndex/run-state mutations) call
        // `syncSidebarUIState(refresh: true)` directly.
        syncSidebarUIState()
        syncTranscriptUIState()
        syncRunInteractionUIState()
    }

    func syncActiveUIState(tabID: UUID? = nil, invalidation: ActiveUIInvalidation) {
        guard !invalidation.isEmpty else { return }
        #if DEBUG
            perfRecorder.increment("ui.syncActiveUIState", tabID: tabID)
            perfRecorder.event(
                "ui.syncActiveUIState",
                tabID: tabID,
                fields: [
                    "composer": String(invalidation.contains(.composer)),
                    "status": String(invalidation.contains(.statusPills)),
                    "runtime": String(invalidation.contains(.runtimeMetrics)),
                    "transcript": String(invalidation.contains(.transcript)),
                    "run": String(invalidation.contains(.runInteraction))
                ]
            )
        #endif
        if invalidation.contains(.composer) {
            syncComposerUIState(tabID: tabID)
        }
        if invalidation.contains(.statusPills) {
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        if invalidation.contains(.runtimeMetrics) {
            syncRuntimeMetricsUIState()
        }
        if invalidation.contains(.transcript) {
            syncTranscriptUIState()
        }
        if invalidation.contains(.runInteraction) {
            syncRunInteractionUIState()
        }
    }
}
