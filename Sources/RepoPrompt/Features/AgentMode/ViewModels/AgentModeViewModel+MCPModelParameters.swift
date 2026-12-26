import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptSettingsCore

extension AgentModeViewModel {
    typealias MCPModelParameterSelectionStagingRollback = AgentSessionComposerSubmitRuntime.ModelParameterRollback

    func mcpStageModelParameterSelections(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        selections: [ACPModelParameterSelection]
    ) async throws -> MCPModelParameterSelectionStagingRollback? {
        guard !selections.isEmpty else { return nil }
        guard let agentRaw, let agent = AgentProviderKind(rawValue: agentRaw), agent.acpProviderID != nil, let modelRaw else {
            throw MCPError.invalidParams("Model parameters require an explicit ACP model selection.")
        }
        let (rollback, didStore) = try await runtimeHost.w25_stageModelParameters(
            tabID: tabID,
            agent: agent,
            modelRaw: modelRaw,
            selections: selections
        )
        if didStore, tabID == currentTabID {
            syncComposerUIState()
            syncRunInteractionUIState()
        }
        return rollback
    }

    func mcpRollbackStagedModelParameterSelections(_ rollback: MCPModelParameterSelectionStagingRollback) async {
        guard let tabID = await runtimeHost.w25_rollbackModelParameters(rollback) else { return }
        if tabID == currentTabID {
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }

    func mcpApplyModelParameterSelections(
        tabID: UUID,
        selections: [ACPModelParameterSelection],
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws {
        guard !selections.isEmpty else { return }
        let host = runtimeHost
        let isCurrentCreation = creationHandle.map { freshSessionCreationIsCurrent($0) } ?? false
        try await host.w25RequireSessionConfigurationAdmission(
            tabID: tabID,
            creationHandle: creationHandle,
            requireCurrentCreation: { try host.w25RequireCurrentCreationPreparationSync($0, isCurrentCreation: isCurrentCreation) },
            admitCommand: { try host.w25RuntimeCommandSync(sessionID: $0, requirement: $1) }
        )
        guard try await host.w25_applyModelParameters(tabID: tabID, selections: selections) else { return }
        if tabID == currentTabID {
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }

    func mcpValidateModelParameterSelections(
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selections: [ACPModelParameterSelection]
    ) throws {
        guard !selections.isEmpty else { return }
        guard let providerID = selectedAgent.acpProviderID else {
            throw MCPError.invalidParams("Model parameters are supported only for ACP providers; cannot apply them to \(selectedAgent.displayName).")
        }
        let selectedModel = ACPModelParameterIdentity.canonicalBaseModelRaw(selectedModelRaw, providerID: providerID)
        guard selections.allSatisfy({
            $0.providerID == providerID
                && ACPModelParameterIdentity.canonicalBaseModelRaw($0.baseModelRaw, providerID: providerID) == selectedModel
        }) else {
            throw MCPError.invalidParams("Model parameters do not match the configured \(selectedAgent.displayName) base model.")
        }
    }
}
