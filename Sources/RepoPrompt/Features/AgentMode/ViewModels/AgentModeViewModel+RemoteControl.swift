import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    func remoteCodexToolBinding() -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        runtimeHost.w25RemoteCodexToolBindingSync()
    }

    func remoteCodexToolBindingAsync() async -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        await runtimeHost.w25RemoteCodexToolBinding()
    }

    func mcpApplyRemoteCodexToolMutation(
        settingID: String,
        enabled: Bool,
        expectedRevision: Int
    ) throws -> AgentProviderControlsBinding {
        let current = remoteCodexToolBinding()
        guard current.isMutable else {
            throw MCPError.invalidParams("Tool controls are locked during an active Codex run.")
        }
        guard current.binding.revision == expectedRevision else {
            throw MCPError.invalidParams("Tool settings changed on the Mac. Refresh and try again.")
        }
        let mutation: CodexToolSettingMutation
        switch settingID {
        case "bash": mutation = .bashTool(enabled: enabled)
        case "search": mutation = .searchTool(enabled: enabled)
        case "goals": mutation = .goalSupport(enabled: enabled)
        case "reasoning_summaries": mutation = .reasoningSummaries(enabled: enabled)
        default:
            guard settingID.hasPrefix("mcp:"),
                  let tools = current.binding.codexTools
            else { throw MCPError.invalidParams("Unknown Codex tool setting.") }
            let serverName = String(settingID.dropFirst(4))
            guard let entry = tools.mcpServerEntries.first(where: {
                $0.normalizedName.caseInsensitiveCompare(serverName) == .orderedSame
            }) else { throw MCPError.invalidParams("That MCP server is no longer available.") }
            guard entry.normalizedName.caseInsensitiveCompare(MCPIntegrationHelper.repoPromptMCPServerName) != .orderedSame else {
                throw MCPError.invalidParams("\(RepoPromptMCPServerConfiguration.defaultServerName) is required and cannot be disabled.")
            }
            mutation = .mcpServer(normalizedName: entry.normalizedName, enabled: enabled)
        }
        applyCodexToolSettingMutation(mutation)
        return runtimeHost.w25TopLevelCodexControlsBindingSync()
    }

    static func remoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelCatalog.DiscoveryAgent? {
        AgentSessionRuntimeHost.w25RemoteSelectableDiscoveryAgent(
            for: agent,
            availability: availability,
            codexCoordinator: codexCoordinator,
            codexDynamicModels: codexDynamicModels
        )
    }

    static func remoteDiscoveryAgents(
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> [AgentProviderKind: AgentModelCatalog.DiscoveryAgent] {
        AgentModelCatalog.selectableAgents(availability: availability).reduce(into: [:]) { result, agent in
            result[agent] = remoteSelectableDiscoveryAgent(
                for: agent,
                availability: availability,
                codexCoordinator: codexCoordinator,
                codexDynamicModels: codexDynamicModels
            )
        }
    }

    static func remoteSessionSelectionCapabilities(
        for session: TabSession,
        availability: AgentModelCatalog.AvailabilityContext,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> AgentSessionSelectionCapabilities? {
        AgentSessionRuntimeHost.w25RemoteSessionSelectionCapabilities(
            for: session,
            availability: availability,
            discoveryAgents: discoveryAgents
        )
    }

    static func remoteDefaultSelection(
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentSessionResolvedConfiguration {
        let normalized = freshComposerSelection(
            availability: availability,
            codexDynamicModels: codexDynamicModels
        )
        let discoveryAgent = remoteSelectableDiscoveryAgent(
            for: normalized.agent,
            availability: availability,
            codexCoordinator: codexCoordinator,
            codexDynamicModels: codexDynamicModels
        )
        let selectedModel = discoveryAgent.flatMap {
            Self.discoveryModel(matching: normalized.modelRaw, in: $0)
        }
        let preferredEffort = normalized.agent == .codexExec
            ? CodexAgentToolPreferences.lastUsedReasoningEffort(forModelRaw: normalized.modelRaw)?.rawValue
            : nil
        return AgentSessionResolvedConfiguration(
            agentRaw: normalized.agent.rawValue,
            modelRaw: selectedModel?.id ?? normalized.modelRaw,
            reasoningEffortRaw: selectedModel.flatMap {
                try? resolveRemoteReasoningEffort(for: $0, agent: normalized.agent, currentEffort: preferredEffort)
            }
        )
    }

    func remoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind
    ) -> AgentModelCatalog.DiscoveryAgent? {
        guard availableAgents.contains(agent) else { return nil }
        let options = modelOptions(for: agent, includeClaudeEffortVariants: false)
        let visible = options.filter { !$0.isPlaceholderDefault }
        let selectable = visible.isEmpty ? options : visible
        guard !selectable.isEmpty else { return nil }

        return AgentModelCatalog.discoveryAgent(
            agent,
            availability: agentAvailabilityContext,
            modelOptions: selectable,
            preferredModelRaw: defaultModelRaw(for: agent)
        )
    }

    /// Pre-indexed model lookup for a `DiscoveryAgent` so snapshot projection resolves
    /// hundreds of persisted sessions in O(1) without rescanning model lists or hitting UserDefaults.
    struct RemoteDiscoveryModelLookup {
        let discoveryAgent: AgentModelCatalog.DiscoveryAgent
        let allowedModelRawValues: [String]
        private let byFoldedID: [String: AgentModelCatalog.DiscoveryModel]
        private let byFoldedStartTarget: [String: AgentModelCatalog.DiscoveryModel]
        private let byFoldedCodexSlug: [String: AgentModelCatalog.DiscoveryModel]
        private let codexCatalogRecords: [CodexDynamicModelRecord]

        init(
            discoveryAgent: AgentModelCatalog.DiscoveryAgent,
            codexCatalogRecords: [CodexDynamicModelRecord] = []
        ) {
            self.discoveryAgent = discoveryAgent
            allowedModelRawValues = discoveryAgent.models.filter(\.available).map(\.id)
            var byID: [String: AgentModelCatalog.DiscoveryModel] = [:]
            var byTarget: [String: AgentModelCatalog.DiscoveryModel] = [:]
            var bySlug: [String: AgentModelCatalog.DiscoveryModel] = [:]
            let records = discoveryAgent.agent == .codexExec
                ? (codexCatalogRecords.isEmpty ? CodexDynamicModelStore.load() : codexCatalogRecords)
                : []
            self.codexCatalogRecords = records
            for model in discoveryAgent.models {
                let idKey = model.id.folding(options: .caseInsensitive, locale: nil)
                if byID[idKey] == nil {
                    byID[idKey] = model
                }
                for target in model.startTargets {
                    let targetKey = target.modelRaw.folding(options: .caseInsensitive, locale: nil)
                    if byTarget[targetKey] == nil {
                        byTarget[targetKey] = model
                    }
                }
                if discoveryAgent.agent == .codexExec {
                    let slugKey = Self.codexSlug(forModelRaw: model.id, records: records)
                    if bySlug[slugKey] == nil {
                        bySlug[slugKey] = model
                    }
                }
            }
            byFoldedID = byID
            byFoldedStartTarget = byTarget
            byFoldedCodexSlug = bySlug
        }

        func matching(_ rawModel: String) -> AgentModelCatalog.DiscoveryModel? {
            let lowered = rawModel.folding(options: .caseInsensitive, locale: nil)
            if let exact = byFoldedID[lowered] {
                return exact
            }
            if let targetMatch = byFoldedStartTarget[lowered] {
                return targetMatch
            }
            guard discoveryAgent.agent == .codexExec else { return nil }
            let requestedSlug = Self.codexSlug(forModelRaw: rawModel, records: codexCatalogRecords)
            return byFoldedCodexSlug[requestedSlug]
        }

        private static func codexSlug(forModelRaw rawModel: String, records: [CodexDynamicModelRecord]) -> String {
            CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: rawModel, catalogRecords: { records })
                .folding(options: .caseInsensitive, locale: nil)
        }
    }

    static func remoteDiscoveryModelLookups(
        from discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> [AgentProviderKind: RemoteDiscoveryModelLookup] {
        let codexRecords = discoveryAgents[.codexExec] != nil ? CodexDynamicModelStore.load() : []
        return discoveryAgents.mapValues { agent in
            RemoteDiscoveryModelLookup(
                discoveryAgent: agent,
                codexCatalogRecords: agent.agent == .codexExec ? codexRecords : []
            )
        }
    }

    func remoteDiscoveryAgents() -> [AgentProviderKind: AgentModelCatalog.DiscoveryAgent] {
        availableAgents.reduce(into: [:]) { result, agent in
            result[agent] = remoteSelectableDiscoveryAgent(for: agent)
        }
    }

    func mcpSessionSelectionCapabilities(
        tabID: UUID,
        sessionID: UUID,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent],
        discoveryLookups: [AgentProviderKind: RemoteDiscoveryModelLookup]? = nil
    ) -> AgentSessionSelectionCapabilities? {
        guard let snapshot = runtimeHost.w25RemoteSessionSnapshotSync(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: availableAgents
        ) else { return nil }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[snapshot.selectedAgent],
            discoveryLookup: discoveryLookups?[snapshot.selectedAgent],
            allowedAgents: snapshot.allowedAgents.filter { discoveryAgents[$0] != nil },
            modelRaw: snapshot.selectedModelRaw,
            reasoningEffortRaw: snapshot.selectedAgent.usesClaudeNativeRuntime
                ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw,
            isMutable: !snapshot.isRunActive && !snapshot.hasBlockingInteraction
                && !snapshot.hasProviderSwitchDelivery
        )
    }

    func mcpSessionSelectionCapabilitiesAsync(
        tabID: UUID,
        sessionID: UUID,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent],
        discoveryLookups: [AgentProviderKind: RemoteDiscoveryModelLookup]? = nil
    ) async -> AgentSessionSelectionCapabilities? {
        guard let snapshot = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: availableAgents
        ) else { return nil }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[snapshot.selectedAgent],
            discoveryLookup: discoveryLookups?[snapshot.selectedAgent],
            allowedAgents: snapshot.allowedAgents.filter { discoveryAgents[$0] != nil },
            modelRaw: snapshot.selectedModelRaw,
            reasoningEffortRaw: snapshot.selectedAgent.usesClaudeNativeRuntime
                ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw,
            isMutable: !snapshot.isRunActive && !snapshot.hasBlockingInteraction
                && !snapshot.hasProviderSwitchDelivery
        )
    }

    func mcpPersistedSessionSelectionCapabilities(
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        isMutable: Bool,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent],
        discoveryLookups: [AgentProviderKind: RemoteDiscoveryModelLookup]? = nil
    ) -> AgentSessionSelectionCapabilities? {
        guard let agentRaw,
              let agent = AgentProviderKind(rawValue: agentRaw),
              let modelRaw,
              !modelRaw.isEmpty
        else {
            return nil
        }
        return remoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[agent],
            discoveryLookup: discoveryLookups?[agent],
            allowedAgents: availableAgents.filter {
                discoveryAgents[$0] != nil && ($0 == agent || (agent.usesClaudeNativeRuntime && $0.usesClaudeNativeRuntime))
            },
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable
        )
    }

    private func remoteSessionSelectionCapabilities(
        discoveryAgent: AgentModelCatalog.DiscoveryAgent?,
        discoveryLookup: RemoteDiscoveryModelLookup? = nil,
        allowedAgents: [AgentProviderKind],
        modelRaw: String,
        reasoningEffortRaw: String?,
        isMutable: Bool
    ) -> AgentSessionSelectionCapabilities? {
        Self.buildRemoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgent,
            discoveryLookup: discoveryLookup,
            allowedAgents: allowedAgents,
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable
        )
    }

    nonisolated static func buildRemoteSessionSelectionCapabilities(
        discoveryAgent: AgentModelCatalog.DiscoveryAgent?,
        discoveryLookup: RemoteDiscoveryModelLookup? = nil,
        allowedAgents: [AgentProviderKind],
        modelRaw: String,
        reasoningEffortRaw: String?,
        isMutable: Bool
    ) -> AgentSessionSelectionCapabilities? {
        guard let discoveryAgent else { return nil }
        let discoveryModel = if let discoveryLookup {
            discoveryLookup.matching(modelRaw)
        } else {
            Self.discoveryModel(matching: modelRaw, in: discoveryAgent)
        }
        let efforts = discoveryModel?.remoteReasoningEfforts(for: discoveryAgent.agent).map(\.id) ?? []
        let selectionReason = isMutable ? nil : "Model and reasoning controls are locked in the current chat state."
        let allowedModels = discoveryLookup?.allowedModelRawValues ?? discoveryAgent.models.filter(\.available).map(\.id)
        return AgentSessionSelectionCapabilities(
            allowedAgentRawValues: allowedAgents.map(\.rawValue),
            allowedModelRawValues: allowedModels,
            allowedReasoningEffortRawValues: efforts,
            resolvedModelRaw: discoveryModel?.id ?? modelRaw,
            resolvedReasoningEffortRaw: reasoningEffortRaw,
            isMutable: isMutable,
            agentUnavailableReason: allowedAgents.count > 1 ? selectionReason : "Start a new chat to switch providers.",
            selectionUnavailableReason: selectionReason
        )
    }

    nonisolated static func resolveRemoteReasoningEffort(
        for model: AgentModelCatalog.DiscoveryModel,
        agent: AgentProviderKind,
        requestedEffort: String? = nil,
        currentEffort: String?
    ) throws -> String? {
        let allowed = model.remoteReasoningEfforts(for: agent).map(\.id)
        if let requestedEffort {
            let normalized = agent == .codexExec
                ? CodexReasoningEffort.parse(requestedEffort)?.rawValue
                : requestedEffort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let normalized, allowed.contains(normalized) else {
                throw MCPError.invalidParams("The requested reasoning effort is unavailable for \(model.name).")
            }
            return normalized
        }
        if let currentEffort, allowed.contains(currentEffort) { return currentEffort }
        return model.remoteDefaultReasoningEffort(for: agent)
    }

    func resolveRemoteLaunchSelection(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?
    ) async throws -> AgentSessionResolvedConfiguration {
        _ = await ensureSessionReady(tabID: tabID)
        guard let snapshot = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: nil,
            availableAgents: availableAgents
        ) else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }) else {
                throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = snapshot.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == snapshot.selectedAgent
            ? Self.discoveryModel(matching: snapshot.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        return AgentSessionResolvedConfiguration(
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort
        )
    }

    func currentRemoteSelection(tabID: UUID, sessionID: UUID) -> AgentSessionResolvedConfiguration? {
        guard let snapshot = runtimeHost.w25RemoteSessionSnapshotSync(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: []
        ) else { return nil }
        let model = remoteSelectableDiscoveryAgent(for: snapshot.selectedAgent).flatMap {
            Self.discoveryModel(matching: snapshot.selectedModelRaw, in: $0)
        }
        return AgentSessionResolvedConfiguration(
            agentRaw: snapshot.selectedAgent.rawValue,
            modelRaw: model?.id ?? snapshot.selectedModelRaw,
            reasoningEffortRaw: snapshot.selectedAgent.usesClaudeNativeRuntime
                ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw
        )
    }

    func currentRemoteSelectionAsync(tabID: UUID, sessionID: UUID) async -> AgentSessionResolvedConfiguration? {
        guard let snapshot = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: []
        ) else { return nil }
        let model = remoteSelectableDiscoveryAgent(for: snapshot.selectedAgent).flatMap {
            Self.discoveryModel(matching: snapshot.selectedModelRaw, in: $0)
        }
        return AgentSessionResolvedConfiguration(
            agentRaw: snapshot.selectedAgent.rawValue,
            modelRaw: model?.id ?? snapshot.selectedModelRaw,
            reasoningEffortRaw: snapshot.selectedAgent.usesClaudeNativeRuntime
                ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw
        )
    }

    func mcpConfigureRemoteSession(
        tabID: UUID,
        sessionID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil
    ) async throws -> AgentSessionResolvedConfiguration {
        if let existing = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: []
        ),
            existing.isRunActive || existing.hasBlockingInteraction
        {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }
        _ = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
        guard let snapshot = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: availableAgents
        ) else {
            throw MCPError.invalidParams("The requested agent session is not currently available.")
        }
        guard !snapshot.isRunActive, !snapshot.hasBlockingInteraction else {
            throw MCPError.invalidParams("Model and effort controls are locked during an active run.")
        }

        let requestedAgent: AgentProviderKind
        if let agentRaw {
            guard let exactAgent = availableAgents.first(where: {
                $0.rawValue.caseInsensitiveCompare(agentRaw) == .orderedSame
            }), snapshot.allowedAgents.contains(exactAgent) else {
                throw MCPError.invalidParams("The provider is locked for this chat. Start a new chat to switch providers.")
            }
            requestedAgent = exactAgent
        } else {
            requestedAgent = snapshot.selectedAgent
        }
        guard let discoveryAgent = remoteSelectableDiscoveryAgent(for: requestedAgent) else {
            throw MCPError.invalidParams("The requested agent is unavailable on this Mac.")
        }

        let currentModel = requestedAgent == snapshot.selectedAgent
            ? Self.discoveryModel(matching: snapshot.selectedModelRaw, in: discoveryAgent)
            : nil
        let requestedModel: AgentModelCatalog.DiscoveryModel
        if let modelRaw {
            guard let exactModel = Self.discoveryModel(matching: modelRaw, in: discoveryAgent),
                  exactModel.available
            else {
                throw MCPError.invalidParams("The requested model is unavailable for \(requestedAgent.displayName).")
            }
            requestedModel = exactModel
        } else if let currentModel {
            requestedModel = currentModel
        } else if let defaultModel = Self.defaultDiscoveryModel(in: discoveryAgent) {
            requestedModel = defaultModel
        } else {
            throw MCPError.invalidParams("No configurable model is available for \(requestedAgent.displayName).")
        }

        let currentEffort: String? = if requestedModel.id == currentModel?.id {
            requestedAgent.usesClaudeNativeRuntime ? snapshot.selectedClaudeEffortRaw : snapshot.selectedReasoningEffortRaw
        } else {
            nil
        }
        let requestedEffort = try Self.resolveRemoteReasoningEffort(
            for: requestedModel, agent: requestedAgent, requestedEffort: reasoningEffortRaw, currentEffort: currentEffort
        )

        try await mcpConfigureSession(
            tabID: tabID,
            agentRaw: requestedAgent.rawValue,
            modelRaw: requestedModel.id,
            reasoningEffortRaw: requestedEffort,
            requireInactiveRunState: true,
            validateDispatch: validateDispatch,
            workspaceAuthority: workspaceAuthority
        )
        let updated = await runtimeHost.w25RemoteSessionSnapshot(
            tabID: tabID,
            expectedSessionID: sessionID,
            availableAgents: []
        ) ?? snapshot
        let resolvedModel = Self.discoveryModel(matching: updated.selectedModelRaw, in: discoveryAgent)
        return AgentSessionResolvedConfiguration(
            agentRaw: updated.selectedAgent.rawValue,
            modelRaw: resolvedModel?.id ?? updated.selectedModelRaw,
            reasoningEffortRaw: updated.selectedAgent.usesClaudeNativeRuntime
                ? updated.selectedClaudeEffortRaw : updated.selectedReasoningEffortRaw
        )
    }

    nonisolated static func discoveryModel(
        matching rawModel: String,
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let exact = agent.models.first(where: { $0.id.caseInsensitiveCompare(rawModel) == .orderedSame }) {
            return exact
        }
        if let targetMatch = agent.models.first(where: { model in
            model.startTargets.contains { $0.modelRaw.caseInsensitiveCompare(rawModel) == .orderedSame }
        }) {
            return targetMatch
        }
        guard agent.agent == .codexExec else { return nil }
        let requestedSlug = CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: rawModel)
        return agent.models.first { model in
            CodexAgentToolPreferences.reasoningEffortPreferenceSlug(forModelRaw: model.id)
                .caseInsensitiveCompare(requestedSlug) == .orderedSame
        }
    }

    private nonisolated static func defaultDiscoveryModel(
        in agent: AgentModelCatalog.DiscoveryAgent
    ) -> AgentModelCatalog.DiscoveryModel? {
        if let defaultTargetModel = agent.models.first(where: { $0.startTargets.contains(where: \.isDefault) }) {
            return defaultTargetModel
        }
        if let defaultRaw = agent.defaults.modelRaw,
           let match = discoveryModel(matching: defaultRaw, in: agent)
        {
            return match
        }
        return agent.models.first(where: \.available)
    }

    static func hasBlockingInteraction(_ session: TabSession) -> Bool {
        AgentSessionRuntimeHost.w25HasBlockingInteraction(session)
    }
}
