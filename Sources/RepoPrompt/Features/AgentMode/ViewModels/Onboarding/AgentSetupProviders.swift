import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider

extension APISettingsViewModel {
    /// Only verified agents which are also enabled and selectable for chat. Neither a key
    /// nor an installed executable by itself is a successful connection.
    var setupProviders: [AgentProviderKind] {
        AgentModelCatalog.selectableAgents(availability: agentAvailability).filter { agent in
            let verified = isVerifiedContextBuilderProvider(agent)
            switch agent {
            case .codexExec:
                guard verified, !codexSessionFence.isFenced, codexManagedLoginFlow == nil, codexError == nil else { return false }
                switch codexConnectionPhase {
                case .idle, .connected: return isCodexConnected
                default: return false
                }
            case .claudeCode: return verified && showsClaudeCodeConnectedBadge && !claudeCodeCLIStatus.isKnownMissing
            case .cursor: return verified && cursorError == nil
            case .openCode: return verified && openCodeError == nil
            case .grokBuild: return verified && grokBuildError == nil
            case .antigravity: return isAntigravityConnected && antigravityError == nil
            case .devin: return AgentModelCatalog.resolvedACPDiscoveredModels(for: agent)?.preferredModelRaw != nil
            case .claudeCodeGLM: return compatibleBackendLastTestResult[.glmZAI]?.isSuccess == true
            case .kimiCode: return compatibleBackendLastTestResult[.kimi]?.isSuccess == true
            case .customClaudeCompatible: return compatibleBackendLastTestResult[.custom]?.isSuccess == true
            }
        }
    }

    /// Nil until the launch check ends. A saved connection counts before it is checked, and an
    /// installed Devin counts only once its models are known.
    var hasConnectedProvider: Bool? {
        if directConnectedCLIProviders.contains(where: { $0 != .devin }) || hasActiveClaudeCompatibleBackend || !setupProviders.isEmpty { return true }
        return isContextBuilderProviderValidationComplete || AgentOnboardingGate.isSetupPending ? false : nil
    }

    func setupTarget(for model: AgentModelCatalog.NormalizedAgentSelection, defaults: UserDefaults = .standard) -> AgentSetupTarget? {
        let agent = model.agent
        guard !hasPreparedForWindowClose, setupProviders.contains(agent),
              AgentModelCatalog.isValid(
                  rawModel: model.modelRaw,
                  for: agent,
                  availability: agentModeAvailabilityContext,
                  codexDynamicModels: availableCodexModels
              ) else { return nil }
        return AgentSetupTarget(
            model: model,
            account: agent == .codexExec ? managedCodexAccount : nil,
            savedModel: AgentModeViewModel.lastUsedModels(defaults: defaults)[agent.rawValue],
            revision: cliConnectionRevisions[agent, default: 0],
            fence: agent == .codexExec ? codexSessionFence.capturePublicationToken() : nil
        )
    }

    func isCurrentSetupTarget(_ target: AgentSetupTarget, defaults: UserDefaults = .standard) -> Bool {
        setupTarget(for: target.model, defaults: defaults) == target
    }
}

/// Account revisions are window-local; compare the actual managed account across windows.
struct AgentSetupTarget: Equatable {
    let model: AgentModelCatalog.NormalizedAgentSelection
    let account: CodexManagedAccount?
    let savedModel: String?
    fileprivate let revision: UInt64
    fileprivate let fence: CodexManagedSessionFence.Token?
}
