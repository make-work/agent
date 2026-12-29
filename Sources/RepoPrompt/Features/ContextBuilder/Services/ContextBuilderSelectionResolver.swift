import Foundation
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Chooses the agent and model for a Context Builder run: the saved choice while it is usable,
/// otherwise a connected provider that suits discovery.
enum ContextBuilderSelectionResolver {
    static func resolve(
        _ profile: AgentModelsSettingsProfile,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        let agentRaw = profile.contextBuilderAgentRaw
        return resolve(
            persistedAgentRaw: agentRaw,
            persistedModelRaw: agentRaw.flatMap { profile.contextBuilderModelsByAgent?[$0] },
            availability: availability
        )
    }

    /// Restores a usable saved Context Builder agent, using its catalog default when the saved model is absent or blank.
    /// Invalid nonempty models or unavailable agents fall back without replacing the saved choice.
    static func resolve(
        persistedAgentRaw: String?,
        persistedModelRaw: String?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        if let agentRaw = persistedAgentRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
           let agent = AgentProviderKind(rawValue: agentRaw),
           agent.switchedOffMessage != nil || savedSelectionIssue(agentRaw: agentRaw, modelRaw: persistedModelRaw, availability: availability) == nil
        {
            guard AgentModelCatalog.AgentSelectionSurface.contextBuilder.allows(agent) else { return nil }
            return AgentModelCatalog.normalizeSelection(
                agentRaw: agent.rawValue,
                modelRaw: persistedModelRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
                availability: availability,
                surface: .contextBuilder
            )
        }

        if let preferred = preferredFallback(availability: availability) {
            return AgentModelCatalog.normalizeSelection(
                agentRaw: preferred.agent.rawValue,
                modelRaw: preferred.model.rawValue,
                availability: availability,
                surface: .contextBuilder
            )
        }

        guard let availableAgent = AgentModelCatalog.selectableAgents(
            availability: availability,
            surface: .contextBuilder
        ).first(where: { $0 != .antigravity && $0 != .devin }) else {
            return nil
        }
        return AgentModelCatalog.normalizeSelection(
            agentRaw: availableAgent.rawValue,
            modelRaw: nil,
            availability: availability
        )
    }

    private static func preferredFallback(
        availability: AgentModelCatalog.AvailabilityContext
    ) -> (agent: AgentProviderKind, model: AgentModel)? {
        if availability.codexAvailable {
            let modelRaw = AgentModelCatalog.preferredCodexFamilyModelRaw("luna", effort: .low) ?? AgentModel.gpt6LunaLow.rawValue
            return (.codexExec, AgentModel.resolvedModel(forRaw: modelRaw, agentKind: .codexExec) ?? .gpt6LunaLow)
        }
        if availability.claudeCodeAvailable { return (.claudeCode, .claudeSonnet) }
        if availability.cursorAvailable { return (.cursor, .cursorComposer2) }
        return nil
    }

    static func savedSelectionIssue(
        agentRaw: String?,
        modelRaw: String?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> String? {
        guard let raw = agentRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard let agent = AgentProviderKind(rawValue: raw) else { return "Unknown provider: \(raw)." }
        if let refusal = agent.switchedOffMessage { return refusal }
        switch AgentModelCatalog.AgentSelectionSurface.contextBuilder.eligibility(for: agent, availability: availability) {
        case .unsupportedOperation:
            return "\(agent.displayName) does not support Context Builder discovery."
        case .unavailableModel:
            return "\(agent.displayName) is not connected."
        case .eligible:
            let model = modelRaw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return model.isEmpty || isValidPersistedModel(model, for: agent, availability: availability)
                ? nil : "The saved \(agent.displayName) model (\(model)) is unavailable."
        }
    }

    private static func isValidPersistedModel(
        _ rawModel: String,
        for agent: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> Bool {
        if agent == .openCode,
           rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
           .caseInsensitiveCompare(AgentModel.defaultModel.rawValue) == .orderedSame
        {
            return true
        }
        return AgentModelCatalog.isValid(rawModel: rawModel, for: agent, availability: availability, surface: .contextBuilder)
    }
}
