import Foundation
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

/// Pre-allocation policy for ordinary, top-level sessions created by an overseer.
enum AgentSessionLanePolicy {
    static let agentSessionLaneMaximumCount = 12

    enum RoleResolutionError: Error, Equatable {
        case roleUnavailable
    }

    struct RoleSelection: Equatable {
        let role: AgentModelCatalog.TaskLabelKind
        let agentRaw: String
        let modelRaw: String
        let reasoningEffortRaw: String?
        let modelParameterSelections: [ACPModelParameterSelection]
    }

    @MainActor
    static func matches(
        _ selection: AgentSessionLanePolicy.RoleSelection,
        session: AgentTabSession
    ) -> Bool {
        guard session.selectedAgent.rawValue == selection.agentRaw,
              selection.reasoningEffortRaw.map({ session.selectedReasoningEffortRaw == $0 }) ?? true
        else { return false }
        if session.selectedAgent == .codexExec {
            let requested = CodexModelSpecifier(raw: selection.modelRaw)
            let installed = CodexModelSpecifier(raw: session.selectedModelRaw)
            return requested.baseModel == installed.baseModel
                && requested.serviceTier == installed.serviceTier
        }
        if session.selectedAgent.usesClaudeNativeRuntime {
            return ClaudeModelSpecifier(raw: selection.modelRaw).baseModel
                == ClaudeModelSpecifier(raw: session.selectedModelRaw).baseModel
        }
        return session.selectedModelRaw == selection.modelRaw
    }

    static func resolveModel(
        _ modelID: String,
        availability: AgentModelCatalog.AvailabilityContext
    ) throws -> RoleSelection {
        let selection = try AgentModelCatalogRuntime.shared.selection(modelID, availability: availability)
        guard AgentModelCatalog.AgentSelectionSurface.general.allows(selection.agent) else {
            throw AgentModelCatalogRuntime.AdmissionError.unavailable
        }
        // Default selection label only: lane creation consumes the model fields and creates
        // an ordinary top-level session, without installing an MCP task role or permissions.
        return RoleSelection(
            role: .pair, agentRaw: selection.agent.rawValue,
            modelRaw: selection.storedModelRaw, reasoningEffortRaw: selection.reasoningEffortRaw,
            modelParameterSelections: []
        )
    }

    @MainActor
    static func resolveRole(
        _ rawRole: String?,
        availability: AgentModelCatalog.AvailabilityContext,
        workspaceID: UUID,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) throws -> RoleSelection {
        let normalized = rawRole?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "pair"
        guard let role = AgentModelCatalog.TaskLabelKind(rawValue: normalized) else {
            throw RoleResolutionError.roleUnavailable
        }
        let effective: AgentModelCatalog.NormalizedAgentSelection
        let modelParameters: [ACPModelParameterSelection]
        if Thread.isMainThread {
            let resolved: (AgentModelCatalog.NormalizedAgentSelection, [ACPModelParameterSelection]) = try MainActor.assumeIsolated {
                if let resolution = MCPAgentRoleDefaultsService.effectiveSelection(
                    for: role,
                    availability: availability,
                    workspaceID: workspaceID,
                    settingsStore: settingsStore
                ) {
                    guard !resolution.overrideUnavailable else { throw RoleResolutionError.roleUnavailable }
                    return (resolution.effective, resolution.modelParameters)
                }
                // A lane may use an executable explicit pin even when the role chain has no
                // recommendation. Do not synthesize a recommendation row or substitute a pin.
                let store = settingsStore ?? GlobalSettingsStore.shared
                guard let storedSelection = MCPAgentRoleDefaultsService.executableStoredSelection(
                    for: role,
                    overrides: store.mcpAgentRoleOverrides(workspaceID: workspaceID),
                    roleModelParameters: store.mcpAgentRoleModelParameters(workspaceID: workspaceID),
                    availability: availability
                ) else { throw RoleResolutionError.roleUnavailable }
                return (storedSelection.selection, storedSelection.modelParameters)
            }
            effective = resolved.0
            modelParameters = resolved.1
        } else {
            let sessionSettings = GlobalSettingsStore.sharedSessionSettings()
            let overrides = sessionSettings.mcpAgentRoleOverrides(workspaceID: workspaceID)
            let roleModelParameters = sessionSettings.mcpAgentRoleModelParameters(workspaceID: workspaceID)
            let storedSelection = executableStoredRoleSelection(
                for: role,
                overrides: overrides,
                roleModelParameters: roleModelParameters,
                availability: availability
            )
            let recommended: AgentModelCatalog.NormalizedAgentSelection? =
                if let recommendation = AgentModelCatalog.resolveTaskLabelKind(role, availability: availability) {
                    recommendation
                } else {
                    {
                        let model = AgentModelCatalog.defaultModelRaw(for: .antigravity, availability: availability)
                        guard availability.antigravityAvailable, !model.isEmpty else { return nil }
                        return AgentModelCatalog.NormalizedAgentSelection(agent: .antigravity, modelRaw: model)
                    }()
                }
            if let recommended {
                if let storedSelection {
                    effective = storedSelection.selection
                    modelParameters = storedSelection.modelParameters
                } else if overrides?[role.rawValue] != nil {
                    throw RoleResolutionError.roleUnavailable
                } else {
                    effective = recommended
                    modelParameters = []
                }
            } else if let storedSelection {
                effective = storedSelection.selection
                modelParameters = storedSelection.modelParameters
            } else {
                throw RoleResolutionError.roleUnavailable
            }
        }
        guard AgentModelCatalog.AgentSelectionSurface.general.allows(effective.agent),
              AgentModelCatalog.isValid(
                  rawModel: effective.modelRaw,
                  for: effective.agent,
                  availability: availability
              )
        else {
            throw RoleResolutionError.roleUnavailable
        }
        let effort: (model: String?, effort: String?) = switch effective.agent {
        case .antigravity, .devin:
            // These providers encode effort in the model ID, not in a separate session field.
            (effective.modelRaw, nil)
        default:
            AgentExternalMCPRunStarter.extractReasoningEffort(from: effective.modelRaw)
        }
        return RoleSelection(
            role: role,
            agentRaw: effective.agent.rawValue,
            modelRaw: effort.model ?? effective.modelRaw,
            reasoningEffortRaw: effort.effort,
            modelParameterSelections: modelParameters
        )
    }

    private static func executableStoredRoleSelection(
        for role: AgentModelCatalog.TaskLabelKind,
        overrides: [String: String]?,
        roleModelParameters: [String: [ACPModelParameterSelection]]?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> (selection: AgentModelCatalog.NormalizedAgentSelection, modelParameters: [ACPModelParameterSelection])? {
        guard let overrideRaw = overrides?[role.rawValue],
              let parsed = AgentModelSelectionID.parse(overrideRaw),
              let agent = AgentProviderKind(rawValue: parsed.agentRaw)
        else { return nil }
        let modelIsExecutable = agent == .codexExec
            || AgentModelCatalog.isValid(rawModel: parsed.modelRaw, for: agent, availability: availability)
        guard AgentOperationEligibility.AgentOperation.subAgent.eligibility(
            for: agent,
            available: AgentModelCatalog.isAgentAvailable(agent, availability: availability) && modelIsExecutable
        ).isEligible else { return nil }
        let selection = AgentModelCatalog.NormalizedAgentSelection(agent: agent, modelRaw: parsed.modelRaw)
        let modelParameters: [ACPModelParameterSelection] = if let providerID = agent.acpProviderID, let bucket = roleModelParameters?[role.rawValue] {
            ACPModelParameterSelection.selections(
                for: providerID, activeBaseModelRaw: selection.modelRaw, from: bucket
            )
        } else {
            []
        }
        return (selection, modelParameters)
    }
}
