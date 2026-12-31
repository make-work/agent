import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts

extension AgentModeViewModel {
    /// The predicate shared with MCP deliberately stays locked, so only the picker can switch this way.
    private func pickNeedsProviderSwitch(_ agent: AgentProviderKind, snapshot: W25TabSessionSnapshot?) -> Bool {
        snapshot?.hasPendingHandoffProviderSwitch == true || !canSelectAgentInCurrentChat(agent)
    }

    /// True if the pick is a provider switch, or if a running switch owns the model until it has ended.
    @discardableResult
    func requestProviderSwitchSelection(
        agent: AgentProviderKind, model: String, tabID: UUID?, cursorParameter: AgentProviderPick.CursorParameter? = nil
    ) -> Bool {
        guard let tabID, let session = sessions[tabID], currentTabID == tabID else { return false }
        let host = runtimeHost
        let snapshot = host.w25_cachedTabSnapshot(for: tabID).flatMap { $0.sessionObjectID == ObjectIdentifier(session) ? $0 : nil }
        let isSwitching = providerSwitchMutation?.tabID == tabID || providerPickUnderway?.tabID == tabID
        let live = session.liveProjectionMirror()
        let currentModel = live?.selectedAgent == agent ? live?.selectedModelRaw : nil
        let pick = AgentProviderPick(
            agent: agent, modelRaw: model.isEmpty ? currentModel ?? defaultModelRaw(for: agent) : model, cursorParameter: cursorParameter
        )
        let replacesPick = (isSwitching || snapshot?.composerSessionSnapshot?.shownPick != nil) && currentModel == nil
        // Switching to the model in use would only start its thread again.
        let isInUse = cursorParameter == nil && pick.modelRaw == currentModel
        let isSwitch = replacesPick || !isInUse && pickNeedsProviderSwitch(agent, snapshot: snapshot)
        guard let snapshot else { return isSwitch || isSwitching }
        #if DEBUG
            let overrides = AgentSessionHandoffRuntime.SwitchOverrides(
                idleProbe: test_providerSwitchIdleProbe, idleExpiry: test_providerSwitchIdleExpiry,
                retirement: test_providerSwitchRetirement, beforeSave: test_providerSwitchBeforeSave
            )
        #else
            let overrides = AgentSessionHandoffRuntime.SwitchOverrides()
        #endif
        let admission = w25MakeQueueAdmission(for: tabID)
        guard isSwitch else {
            // A pick that still waits is taken back.
            if currentModel != nil {
                let appliesSettings = !ui.composer.props.areModelControlsDisabled
                host.w25EnqueueDraftOp { host in
                    host.scope.handoff.withdrawPick(
                        for: pick, tabID: tabID, binding: snapshot.currentRestorationBindingToken, appliesSettings: appliesSettings,
                        overrides: overrides, admission: admission
                    )
                }
            }
            return isSwitching || snapshot.hasPendingHandoffProviderSwitch
        }
        let id = UUID()
        providerPickUnderway = (id, tabID)
        // In the order of the clicks and key presses. Only the switch itself runs outside it.
        host.w25EnqueueDraftOp { [weak self] host in
            let running = host.scope.handoff.applyPick(
                pick, tabID: tabID, binding: snapshot.currentRestorationBindingToken, overrides: overrides, admission: admission
            )
            Task { @MainActor [weak self] in
                await running?.value
                if self?.providerPickUnderway?.id == id { self?.providerPickUnderway = nil }
            }
        }
        return true
    }
}
