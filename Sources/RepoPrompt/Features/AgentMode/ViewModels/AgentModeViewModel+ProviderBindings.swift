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
        if interactionRuntime.setAutoEditEnabled(enabled, for: session(for: tabID)) == nil {
            syncAllActiveUIState()
        }
    }

    func setProviderPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        let providerID = providerBindingService.setPermissionLevel(id)
        // Secure Antigravity writes refresh every window through the store notification.
        guard providerID != .antigravity || providerBindingService.preferences.securePermissions == nil else { return }
        providerPreferenceDidChange(providerID, bumpProviderBindingRevision: false)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        providerBindingService.applyCodexToolSettingMutation(mutation)
        providerPreferenceDidChange(.codex, bumpProviderBindingRevision: false)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        providerBindingService.applyClaudeToolSettingMutation(mutation)
        providerPreferenceDidChange(.claude, bumpProviderBindingRevision: false)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        if let tabID = currentTabID {
            switch runtimeSessionStore.administration.setClaudeEffortLevel(
                level,
                tabID: tabID,
                providerBindingService: providerBindingService,
                claudeCoordinator: claudeCoordinator
            ) {
            case let .applied(session):
                updateBindingsFromSession(session)
            case .unsupported:
                return
            case .notClaudeSession:
                providerBindingService.setClaudeEffortLevel(level)
            }
        } else {
            providerBindingService.setClaudeEffortLevel(level)
        }
        syncAllActiveUIState()
    }

    func restoreClaudeEffort(from persisted: AgentSession, to session: TabSession) {
        runtimeSessionStore.administration.restoreClaudeEffort(
            from: persisted,
            to: session,
            claudeCoordinator: claudeCoordinator
        )
    }

    func providerPreferenceDidChange(
        _ providerID: AgentProviderBindingID,
        bumpProviderBindingRevision: Bool = true
    ) {
        if bumpProviderBindingRevision {
            providerBindingService.bumpRevision(for: providerID)
        }
        if providerBindingService.preferences.securePermissions == nil {
            runtimeHost.applyProviderPermissionPreferenceChange(providerID)
        }
        providerBindingService.providerPreferenceChanged(
            providerID: providerID,
            sessions: Array(sessions.values),
            currentTabID: currentTabID,
            codexCoordinator: codexCoordinator,
            scheduleSave: { [weak self] tabID in
                self?.persistenceRuntime.scheduleSave(for: tabID)
            },
            updateActiveBindings: { [weak self] session in
                self?.updateBindingsFromSession(session)
            }
        )
        syncAllActiveUIState()
    }
}
