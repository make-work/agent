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
        let epoch = !registry.admissionIsClosed(for: owner) && registry.hasLiveOwner(owner)
            ? registry.awarenessVersion(for: owner).epoch : nil
        guard oracleBackgroundLiveEpochs[owner] != epoch else { return }
        // Publish the registry epoch immediately; the actor hop only gates the UI refresh.
        oracleBackgroundLiveEpochs[owner] = epoch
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
        runtimeHost.w25ComposerOracleBackgroundCancelTarget(
            tabID: tabID, workspaceID: workspaceManager?.activeWorkspaceID, liveEpochs: oracleBackgroundLiveEpochs,
            isEpochCurrent: isOracleBackgroundEpochCurrent
        )
    }

    private func isOracleBackgroundEpochCurrent(owner: OracleBackgroundInvocationRegistry.Owner, epoch: UUID) -> Bool {
        !oracleBackgroundRegistry.admissionIsClosed(for: owner) && oracleBackgroundRegistry.awarenessVersion(for: owner).epoch == epoch
    }

    @discardableResult
    func cancelOracleBackground(target: OracleBackgroundCancelTarget) async -> Bool {
        guard let session = target.session else { return false }
        let host = runtimeHost
        return await host.w25CancelOracleBackground(
            .init(owner: target.owner, epoch: target.epoch, sessionIdentity: ObjectIdentifier(session),
                  parentTerminalCommitID: target.parentTerminalCommitID)
        ) { [weak self] target in
            await self?.w25IsOracleBackgroundTargetCurrent(target, host: host) == true
        }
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
        runtimeHost.w25ComposerRunCancelTarget(tabID: tabID)
    }

    func composerSessionSnapshot(for tabID: UUID, session explicitSession: TabSession? = nil) -> AgentComposerSessionSnapshot? {
        runtimeHost.w25ComposerSessionSnapshot(tabID: tabID, session: explicitSession)
    }

    func makeComposerProps(tabID: UUID? = nil) -> AgentComposerProps {
        AgentComposerProjection.props(vm: self, subject: .currentTab, tabID: tabID)
    }

    /// Pure presentation: no companion lookup, configuration IO, or permission probing.
    func computerUseComposerProps(session: AgentTabSession?) -> AgentComputerUseComposerProps {
        runtimeHost.w25ComputerUseComposerProps(session: session)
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
        runtimeHost.w25ACPModelParameterControls(
            session: session, selectedAgent: agent ?? selectedAgent, selectedModelRaw: model ?? selectedModelRaw,
            openCodeModelParameterObservation: openCodeModelParameterObservation, fallbackWorkspacePath: workspacePathProvider()
        )
    }

    func makeComposerSubmitTarget(tabID: UUID?, session: TabSession?) -> AgentComposerSubmitTarget? {
        runtimeHost.w25MakeComposerSubmitTarget(
            tabID: tabID, session: session, activationAllowsSubmission: refusedWorkspaceActivationOwner == nil
                && (canonicalWorkspaceHostPreparation == nil || !isAwaitingWorkspaceAdoption),
            workspaceSwitchInFlight: workspaceSwitchInFlight,
            allowsMaterialization: isAgentModeActive || canonicalWorkspaceHostPreparation == nil,
            initialStartLocation: { initialStartLocationProps(tabID: $0)?.selection },
            carrierSessionID: explicitActiveSessionID(for:), materialize: { self.session(for: $0) }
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
