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
        if let activeSession, activeSession.selectedAgent.usesClaudeTooling {
            guard AgentModelCatalog.supportedClaudeEfforts(
                forSelectedModelRaw: activeSession.selectedModelRaw,
                agentKind: activeSession.selectedAgent
            ).contains(level) else { return }
            activeSession.selectedClaudeEffortRaw = level.rawValue
            providerBindingService.setClaudeEffortLevel(
                level,
                forModelRaw: activeSession.selectedModelRaw,
                agentKind: activeSession.selectedAgent
            )
            if activeSession.isMCPOriginated {
                activeSession.selectedReasoningEffortRaw = level.rawValue
            }
            activeSession.isDirty = true
            persistenceRuntime.scheduleSave(for: activeSession)
            updateBindingsFromSession(activeSession)
            claudeCoordinator.scheduleApplyCurrentClaudeModelAndEffortIfPossible(
                for: activeSession,
                reason: "claude_effort_changed"
            )
        } else {
            providerBindingService.setClaudeEffortLevel(level)
        }
        syncAllActiveUIState()
    }

    func restoreClaudeEffort(from persisted: AgentSession, to session: TabSession) {
        session.selectedClaudeEffortRaw = session.selectedAgent.usesClaudeTooling
            ? persisted.agentReasoningEffort : nil
        if session.selectedAgent.usesClaudeTooling {
            _ = claudeCoordinator.currentClaudeEffortLevel(for: session)
        }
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
