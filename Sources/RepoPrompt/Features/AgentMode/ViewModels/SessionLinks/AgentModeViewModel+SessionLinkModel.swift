import Foundation
import RepoPromptDomainRuntime

extension AgentModeViewModel {
    /// Workspace-qualified projection lookup; command admission uses the runtime writer instead.
    func agentSessionLinkModelIdentity(
        workspaceID: UUID, tabID: UUID, sessionID: UUID
    ) -> AgentSessionLifecycleAuthority.Identity? {
        guard let tab = workspaceManager?.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
              tab.activeAgentSessionID == sessionID
        else { return nil }
        if let snapshot = w25_liveTabSnapshot(for: tabID), snapshot.activeAgentSessionID == sessionID {
            return AgentSessionLifecycleAuthority.Identity(
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: sessionID,
                persistentBindingGeneration: snapshot.persistentBinding?.generation,
                bindingTransitionGeneration: snapshot.bindingTransitionGeneration
            )
        }
        _ = sessionDirectory.flushPendingBatch()
        if let scopeID = w25_runtimeScopeID ?? w25EnsureScopeIDCached(),
           let entry = sessionDirectory.snapshot.entry(scopeID: scopeID, tabID: tabID),
           entry.sessionID == sessionID
        {
            return AgentSessionLifecycleAuthority.Identity(
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: sessionID,
                persistentBindingGeneration: entry.bindingGeneration,
                bindingTransitionGeneration: entry.bindingTransitionGeneration
            )
        }
        return nil
    }

    func agentSessionLinkModelIdentityAsync(
        workspaceID: UUID, tabID: UUID, sessionID: UUID
    ) async -> AgentSessionLifecycleAuthority.Identity? {
        guard let tab = workspaceManager?.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
              tab.activeAgentSessionID == sessionID
        else { return nil }
        return await runtimeHost.w25ModelIdentity(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
    }

    /// Optional projection only. The writer has already committed the session configuration.
    func publishSessionLinkModelConfiguration(_ session: TabSession, selection: AgentModelCatalogRuntime.Selection) {
        let host = runtimeHost
        Task { [weak self] in
            guard let self,
                  let snapshot = await host.w25ModelConfigurationSnapshotSync(for: session, selection: selection)
            else { return }
            self.publishSessionLinkModelConfiguration(snapshot)
        }
    }

    func publishSessionLinkModelConfiguration(_ snapshot: AgentSessionRuntimeHost.W25ModelConfigurationSnapshot) {
        guard snapshot.tabID == currentTabID else { return }
        let restoring = isRestoringState
        isRestoringState = true
        defer { isRestoringState = restoring }
        selectedModelRaw = snapshot.selectedModelRaw
        selectedReasoningEffortRaw = snapshot.selectedReasoningEffortRaw
        // Permission/tool chrome refreshes through the normal binding path. Do not resolve
        // parameter/worktree/catalogue state here or mutate persisted parameter pins.
        var props = ui.composer.props
        props.selectedModelRaw = snapshot.selectedModelRaw
        props.selectedModelDisplayName = snapshot.displayName
        props.selectedReasoningEffortRaw = snapshot.selectedReasoningEffortRaw
        props.selectedReasoningEffortDisplayName = selectedReasoningEffortDisplayName
        props.acpModelParameterControls = []
        ui.composer.update(props)
    }
}
