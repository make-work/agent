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
        let tabID = tabID ?? currentTabID
        // Every window shares the default for new chats. Stored in the click, so the last click wins.
        // A read-only chat always refuses "on", so that must not become the default either.
        if !enabled || tabID.flatMap({ w25_liveTabSnapshot(for: $0) })?.blocksProviderOperations != true {
            ApplyEditsApprovalStore.setGlobalDefaultAutoEditEnabled(enabled)
        }
        guard let tabID else {
            autoEditEnabled = enabled
            syncAllActiveUIState()
            return
        }
        // Saved sessions must finish restoration before accepting a manual mutation.
        let clickedOwner = modelSelectionOwner(for: tabID)
        let mayCreateSession = tabID == currentTabID
        let approvalStore = applyEditsApprovalStore
        enqueueSettingChange { [weak self] host in
            var owner = clickedOwner
            if owner == nil, mayCreateSession, let self, runtimeHost === host {
                _ = await session(for: tabID)
                owner = modelSelectionOwner(for: tabID)
            }
            // A chat known at the click gets the change even if the window shows another workspace by now.
            var applied = false
            if let owner {
                applied = await host.w25_setAutoEditEnabled(enabled, owner: owner, approvalStore: approvalStore)
            }
            guard !applied, let self, runtimeHost === host else { return }
            syncAllActiveUIState()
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
            // The chats behind the click need the new level even if the window shows another workspace by now.
            await self?.providerPreferenceDidChangeAsync(providerID, on: host)
        }
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        writeCodexToolSettingMutation(mutation)
        providerPreferenceDidChange(.codex)
    }

    func applyCodexToolSettingMutationAsync(_ mutation: CodexToolSettingMutation) async {
        writeCodexToolSettingMutation(mutation)
        await providerPreferenceDidChangeAsync(.codex)
    }

    private func writeCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        let preferences = providerBindingService.preferences
        AgentProviderPreferenceSnapshotStore.writeCodexToolSettingMutation(
            mutation, defaults: preferences.defaults, securePermissions: preferences.securePermissions
        )
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        let preferences = providerBindingService.preferences
        AgentProviderPreferenceSnapshotStore.writeClaudeToolSettingMutation(
            mutation, defaults: preferences.defaults, securePermissions: preferences.securePermissions
        )
        providerPreferenceDidChange(.claude)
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
        // The chats behind the change hear about it even if the window shows another workspace by now.
        let host = runtimeHost
        Task { @MainActor [weak self] in
            await self?.providerPreferenceDidChangeAsync(
                providerID,
                bumpProviderBindingRevision: bumpProviderBindingRevision,
                on: host
            )
        }
    }

    func providerPreferenceDidChangeAsync(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true,
        on host: AgentSessionRuntimeHost? = nil
    ) async {
        let host = host ?? runtimeHost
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
