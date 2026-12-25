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
    ) throws -> MCPModelParameterSelectionStagingRollback? {
        guard !selections.isEmpty else { return nil }
        guard let agentRaw, let agent = AgentProviderKind(rawValue: agentRaw), agent.acpProviderID != nil, let modelRaw else {
            throw MCPError.invalidParams("Model parameters require an explicit ACP model selection.")
        }
        guard let session = session(for: tabID, createIfNeeded: false) else {
            throw MCPError.internalError("Failed to resolve the Agent session for model parameter configuration.")
        }
        return try AgentSessionComposerSubmitRuntime.stageModelParameters(selections, for: session) {
            try mcpStoreModelParameterSelections(
                tabID: tabID, selectedAgent: agent, selectedModelRaw: modelRaw, selections: selections, schedulePersistence: false
            )
        }
    }

    func mcpRollbackStagedModelParameterSelections(_ rollback: MCPModelParameterSelectionStagingRollback) {
        guard let session = session(for: rollback.session.tabID, createIfNeeded: false),
              AgentSessionComposerSubmitRuntime.rollbackModelParameters(rollback, for: session) else { return }
        persistenceRuntime.scheduleSave(for: session)
        if session.tabID == currentTabID {
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }

    func mcpApplyModelParameterSelections(
        tabID: UUID,
        selections: [ACPModelParameterSelection],
        creationHandle: AgentSessionCreationHandle? = nil
    ) throws {
        guard !selections.isEmpty else { return }
        guard let session = session(for: tabID, createIfNeeded: false) else {
            throw MCPError.internalError("Failed to resolve the Agent session for model parameter configuration.")
        }
        try requireSessionConfigurationAdmission(session, creationHandle: creationHandle)
        try mcpStoreModelParameterSelections(
            tabID: tabID, selectedAgent: session.selectedAgent, selectedModelRaw: session.selectedModelRaw,
            selections: selections, schedulePersistence: true
        )
    }

    func mcpValidateModelParameterSelections(
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selections: [ACPModelParameterSelection]
    ) throws {
        try AgentSessionRuntimeHost.validateMCPModelParameters(
            selectedAgent: selectedAgent, selectedModelRaw: selectedModelRaw, parameters: selections
        )
    }

    private func mcpStoreModelParameterSelections(
        tabID: UUID,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        selections: [ACPModelParameterSelection],
        schedulePersistence: Bool
    ) throws {
        guard let session = session(for: tabID, createIfNeeded: false) else {
            throw MCPError.internalError("Failed to resolve the Agent session for model parameter configuration.")
        }
        guard try AgentSessionComposerSubmitRuntime.storeModelParameters(
            selections, for: session, agent: selectedAgent, model: selectedModelRaw
        ) else { return }
        if schedulePersistence { persistenceRuntime.scheduleSave(for: tabID) }
        if tabID == currentTabID {
            syncComposerUIState()
            syncRunInteractionUIState()
        }
    }
}
