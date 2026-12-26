import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

@MainActor
extension AgentModeViewModel {
    func toggleAutoEdit() {
        setAutoEditEnabled(!autoEditEnabled)
    }

    func setAutoEditEnabled(_ enabled: Bool, tabID: UUID? = nil) {
        guard let tabID = tabID ?? currentTabID else {
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
            autoEditEnabled = enabled
            syncAllActiveUIState()
            return
        }
        // Saved sessions must finish restoration before accepting a manual mutation.
        let clickedOwner = modelSelectionOwner(for: tabID)
        let mayCreateSession = tabID == currentTabID
        let approvalStore = applyEditsApprovalStore
        enqueueSettingChange { [weak self] host in
            guard let self, runtimeHost === host else { return }
            var owner = clickedOwner
            if owner == nil, mayCreateSession {
                _ = await session(for: tabID)
                owner = modelSelectionOwner(for: tabID)
            }
            var applied = false
            if let owner {
                applied = await host.w25_setAutoEditEnabled(enabled, owner: owner, approvalStore: approvalStore)
            }
            guard runtimeHost === host else { return }
            if !applied {
                syncAllActiveUIState()
            }
        }
    }

    /// The level belongs to the provider, so it applies to every chat that uses that provider.
    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let providerID = id.providerID
        let preferences = providerBindingService.preferences
        // Stored in the click, so a request that arrives next is judged by the new level.
        AgentProviderPreferenceSnapshotStore.writePermissionLevel(
            id, defaults: preferences.defaults, securePermissions: preferences.securePermissions
        )
        // Secure Antigravity writes refresh every window through the store notification.
        guard providerID != .antigravity || preferences.securePermissions == nil else { return }
        enqueueSettingChange { [weak self] host in
            guard let self, runtimeHost === host else { return }
            await providerPreferenceDidChangeAsync(providerID)
        }
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        if providerBindingService.preferences.defaults === UserDefaults.standard, let change = mutation.booleanPreference {
            change.preference.setEnabledInGlobalSettingsStore(change.enabled)
            providerPreferenceDidChange(.codex)
            return
        }
        Task { @MainActor [weak self] in
            await self?.applyCodexToolSettingMutationAsync(mutation)
        }
    }

    func applyCodexToolSettingMutationAsync(_ mutation: CodexToolSettingMutation) async {
        let host = runtimeHost
        await host.w25_applyCodexToolSettingMutation(mutation)
        guard runtimeHost === host else { return }
        await providerPreferenceDidChangeAsync(.codex, bumpProviderBindingRevision: false)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        let host = runtimeHost
        Task { @MainActor [weak self] in
            await host.w25_applyClaudeToolSettingMutation(mutation)
            guard let self, runtimeHost === host else { return }
            providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
        }
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        let owner = modelSelectionOwner(for: currentTabID)
        enqueueSettingChange { [weak self] host in
            let result = await host.w25_setClaudeEffortLevel(level, owner: owner)
            guard let self, runtimeHost === host else { return }
            switch result {
            case let .applied(appliedTabID):
                if let session = sessions[appliedTabID] {
                    updateBindingsFromSession(session)
                }
            case .unsupported:
                return
            case .notClaudeSession:
                break
            }
            syncAllActiveUIState()
        }
    }

    func providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) {
        Task { @MainActor [weak self] in
            await self?.providerPreferenceDidChangeAsync(
                providerID,
                bumpProviderBindingRevision: bumpProviderBindingRevision
            )
        }
    }

    func providerPreferenceDidChangeAsync(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) async {
        let host = runtimeHost
        let tabID = currentTabID
        let updatedActiveTabID = await host.w25_providerPreferenceDidChange(
            providerID,
            bumpProviderBindingRevision: bumpProviderBindingRevision,
            currentTabID: tabID
        )
        guard runtimeHost === host else { return }
        if let updatedActiveTabID, let session = sessions[updatedActiveTabID] {
            updateBindingsFromSession(session)
        }
        syncAllActiveUIState()
    }
}
