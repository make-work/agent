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
        _ = session(for: tabID)
        if !runtimeHost.w25_setAutoEditEnabled(enabled, tabID: tabID, approvalStore: applyEditsApprovalStore) {
            syncAllActiveUIState()
        }
    }

    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let update = runtimeHost.w25_setProviderPermissionLevel(id)
        // Secure Antigravity writes refresh every window through the store notification.
        guard update.shouldNotifyChange else { return }
        providerPreferenceDidChange(update.providerID, bumpProviderBindingRevision: false)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        runtimeHost.w25_applyCodexToolSettingMutation(mutation)
        providerPreferenceDidChange(.codex, bumpProviderBindingRevision: false)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        runtimeHost.w25_applyClaudeToolSettingMutation(mutation)
        providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        switch runtimeHost.w25_setClaudeEffortLevel(level, tabID: currentTabID) {
        case let .applied(tabID):
            if let session = sessions[tabID] {
                updateBindingsFromSession(session)
            }
        case .unsupported:
            return
        case .notClaudeSession:
            break
        }
        syncAllActiveUIState()
    }

    func restoreClaudeEffort(from persisted: AgentSession, to session: TabSession) {
        if let tabID = sessions.first(where: { $0.value === session })?.key {
            runtimeHost.w25_restoreClaudeEffort(from: persisted, tabID: tabID)
        } else {
            runtimeHost.scope.administration.restoreClaudeEffort(
                from: persisted,
                to: session,
                claudeCoordinator: runtimeHost.claudeCoordinator
            )
        }
    }

    func providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) {
        if let updatedActiveTabID = runtimeHost.w25_providerPreferenceDidChange(
            providerID,
            bumpProviderBindingRevision: bumpProviderBindingRevision,
            currentTabID: currentTabID
        ), let session = sessions[updatedActiveTabID] {
            updateBindingsFromSession(session)
        }
        syncAllActiveUIState()
    }
}
