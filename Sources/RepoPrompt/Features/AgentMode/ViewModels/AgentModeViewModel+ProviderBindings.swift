import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts

@MainActor
extension AgentModeViewModel {
    func toggleAutoEdit() {
        setAutoEditEnabled(!autoEditEnabled)
    }

    func setAutoEditEnabled(_ enabled: Bool) {
        guard let tabID = currentTabID else {
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
            autoEditEnabled = enabled
            syncAllActiveUIState()
            return
        }
        // Saved sessions must finish restoration before accepting a manual mutation.
        let host = runtimeHost
        let approvalStore = applyEditsApprovalStore
        Task { @MainActor [weak self] in
            guard let self, runtimeHost === host else { return }
            _ = await session(for: tabID)
            let applied = await host.w25_setAutoEditEnabled(enabled, tabID: tabID, approvalStore: approvalStore)
            guard runtimeHost === host else { return }
            if !applied {
                syncAllActiveUIState()
            }
        }
    }

    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let host = runtimeHost
        Task { @MainActor [weak self] in
            let update = await host.w25_setProviderPermissionLevel(id)
            // Secure Antigravity writes refresh every window through the store notification.
            guard let self, runtimeHost === host, update.shouldNotifyChange else { return }
            providerPreferenceDidChange(update.providerID, bumpProviderBindingRevision: false)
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
        let host = runtimeHost
        let tabID = currentTabID
        Task { @MainActor [weak self] in
            let result = await host.w25_setClaudeEffortLevel(level, tabID: tabID)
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
