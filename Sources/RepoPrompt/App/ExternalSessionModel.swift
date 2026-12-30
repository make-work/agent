import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptShared

/// Selection for a fresh resident writer. No task role, global preference write or control activation.
struct ExternalSessionModel: Equatable {
    let agent: AgentProviderKind
    let model: String
    let effort: String?

    static func resolve(
        _ request: ExternalSessionCreation.Request,
        preferredAgent: AgentProviderKind?, preferredModel: String?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Self? {
        let agent: AgentProviderKind
        let model: String
        if let id = request.modelID {
            guard let selection = try? AgentMCPSelectionResolver.resolveCompound(id, availability: availability),
                  let raw = selection.agentRaw, let kind = AgentProviderKind(rawValue: raw),
                  let rawModel = selection.modelRaw else { return nil }
            agent = kind
            model = rawModel
        } else if let preferredAgent, let preferredModel {
            agent = preferredAgent
            model = preferredModel
        } else {
            let selection = AgentModelCatalog.normalizeSelection(
                agentRaw: preferredAgent?.rawValue, modelRaw: nil, availability: availability, preserveUnavailableAgent: true
            )
            agent = selection.agent
            model = selection.modelRaw
        }
        guard agent.switchedOffMessage == nil, AgentModelCatalog.isAgentAvailable(agent, availability: availability),
              AgentModelCatalog.isValid(rawModel: model, for: agent, availability: availability) else { return nil }
        let embedded: String? = if agent == .codexExec {
            CodexModelSpecifier(raw: model).reasoningEffort?.rawValue
        } else if agent.usesClaudeNativeRuntime {
            ClaudeModelSpecifier(raw: model).explicitEffortLevel?.rawValue
        } else {
            nil
        }
        if let embedded, let requested = request.effort, embedded != requested { return nil }
        let effort = request.effort ?? embedded
        if let effort {
            if agent == .codexExec {
                guard let parsed = CodexReasoningEffort.parse(effort), parsed.rawValue == effort,
                      AgentModelCatalog.codexEffort(parsed, isSupportedForModelRaw: model, availability: availability, codexDynamicModels: nil)
                else { return nil }
            } else {
                guard agent.usesClaudeNativeRuntime,
                      AgentModelCatalog.supportedClaudeEfforts(forSelectedModelRaw: model, agentKind: agent).contains(where: { $0.rawValue == effort })
                else { return nil }
            }
        }
        return Self(agent: agent, model: model, effort: effort)
    }

    @AgentSessionActor
    func configure(_ session: AgentTabSession) {
        session.selectedAgent = agent
        session.selectedModelRaw = model
        if let effort {
            session.selectedReasoningEffortRaw = effort
            if agent.usesClaudeNativeRuntime { session.selectedClaudeEffortRaw = effort }
        }
    }
}
