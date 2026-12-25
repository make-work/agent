import Foundation
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptSettingsCore

// MARK: - MCP Agent Role Defaults Storage

/// Storage boundary for MCP Agent Mode role defaults.
/// Role defaults resolve from the effective Agent Models profile for a workspace;
/// `nil` workspace IDs resolve and mutate global settings.
@MainActor
protocol MCPAgentRoleDefaultsStoring: AnyObject {
    func mcpAgentRoleOverrides(workspaceID: UUID?) -> [String: String]?
    func mcpAgentRoleOverrides(scope: AgentModelsEditingScope) -> [String: String]?
    func updateMCPAgentRoleOverrides(_ overrides: [String: String]?, scope: AgentModelsEditingScope, commit: Bool)
    func mcpAgentRoleModelParameters(scope: AgentModelsEditingScope) -> [String: [ACPModelParameterSelection]]?
    func mcpAgentRoleModelParameters(workspaceID: UUID?) -> [String: [ACPModelParameterSelection]]?
}

extension GlobalSettingsStore: MCPAgentRoleDefaultsStoring {
    func mcpAgentRoleOverrides(workspaceID: UUID?) -> [String: String]? {
        effectiveAgentModelsProfile(workspaceID: workspaceID).mcpAgentRoleOverrides
    }

    func mcpAgentRoleOverrides(scope: AgentModelsEditingScope) -> [String: String]? {
        switch scope {
        case .global:
            globalAgentModelsProfile().mcpAgentRoleOverrides
        case let .workspace(workspaceID):
            workspaceAgentModelsProfile(for: workspaceID)?.mcpAgentRoleOverrides
        }
    }

    func updateMCPAgentRoleOverrides(_ overrides: [String: String]?, scope: AgentModelsEditingScope, commit _: Bool) {
        setAgentModelsMCPAgentRoleOverrides(overrides, scope: scope)
    }

    func mcpAgentRoleModelParameters(scope: AgentModelsEditingScope) -> [String: [ACPModelParameterSelection]]? {
        switch scope {
        case .global:
            globalAgentModelsProfile().mcpAgentRoleModelParameters
        case let .workspace(workspaceID):
            workspaceAgentModelsProfile(for: workspaceID)?.mcpAgentRoleModelParameters
        }
    }

    func mcpAgentRoleModelParameters(workspaceID: UUID?) -> [String: [ACPModelParameterSelection]]? {
        effectiveAgentModelsProfile(workspaceID: workspaceID).mcpAgentRoleModelParameters
    }
}

@MainActor
final class AgentModelsProfileRoleDefaultsStore: MCPAgentRoleDefaultsStoring {
    private var overrides: [String: String]?
    private var roleModelParameters: [String: [ACPModelParameterSelection]]?

    init(
        overrides: [String: String]?,
        roleModelParameters: [String: [ACPModelParameterSelection]]? = nil
    ) {
        self.overrides = overrides
        self.roleModelParameters = roleModelParameters
    }

    func mcpAgentRoleOverrides(workspaceID _: UUID?) -> [String: String]? {
        overrides
    }

    func mcpAgentRoleOverrides(scope _: AgentModelsEditingScope) -> [String: String]? {
        overrides
    }

    func updateMCPAgentRoleOverrides(_ overrides: [String: String]?, scope _: AgentModelsEditingScope, commit _: Bool) {
        self.overrides = overrides
    }

    func mcpAgentRoleModelParameters(scope _: AgentModelsEditingScope) -> [String: [ACPModelParameterSelection]]? {
        roleModelParameters
    }

    func mcpAgentRoleModelParameters(workspaceID _: UUID?) -> [String: [ACPModelParameterSelection]]? {
        roleModelParameters
    }
}

// MARK: - MCP Agent Role Defaults Service

/// Centralized resolution and persistence for MCP agent role defaults.
/// Used by the recommendation engine, settings UI, and MCP runtime.
@MainActor
enum MCPAgentRoleDefaultsService {
    // MARK: - Resolution Result

    enum PinState: Equatable {
        case none
        case unavailable
        case switchedOff(message: String)
        case custom(recommendedDisplayName: String)
        case pinnedToRecommended

        var message: String? {
            switch self {
            case .none:
                nil
            case .unavailable:
                "Saved pin unavailable; using recommended default."
            case let .switchedOff(message):
                message
            case let .custom(recommendedDisplayName):
                "Recommended: \(recommendedDisplayName)"
            case .pinnedToRecommended:
                "Pinned to recommended"
            }
        }

        var actionTitle: String? {
            switch self {
            case .none:
                nil
            case .unavailable, .switchedOff, .pinnedToRecommended:
                "Clear Pin"
            case .custom:
                "Apply"
            }
        }

        var usesWarningStyle: Bool {
            switch self {
            case .unavailable, .switchedOff, .custom:
                true
            case .none, .pinnedToRecommended:
                false
            }
        }
    }

    struct RoleDefaultResolution: Equatable {
        let role: AgentModelCatalog.TaskLabelKind
        let roleLabel: String
        let roleDescription: String

        /// What the recommendation engine says is best for this role.
        let recommended: AgentModelCatalog.NormalizedAgentSelection
        let recommendedDisplayName: String

        /// What will actually be used at runtime (may differ if user overrode).
        let effective: AgentModelCatalog.NormalizedAgentSelection
        let effectiveDisplayName: String

        /// A persisted override exists for this role, even if it currently matches the recommendation.
        let hasStoredOverride: Bool

        /// The effective selection differs from the current recommendation.
        let hasCustomOverride: Bool
        let overrideUnavailable: Bool
        /// Set when the saved pin's provider is switched off. Starting this role is then refused.
        let switchedOffMessage: String?

        /// The stored OpenCode effort pin for this role, filtered to the effective selection's
        /// provider and canonical model. Empty when the role has no valid explicit choice or the
        /// stored bucket no longer matches it.
        let modelParameters: [ACPModelParameterSelection]

        var selectionID: AgentModelSelectionID {
            AgentModelSelectionID(agentRaw: effective.agent.rawValue, modelRaw: effective.modelRaw)
        }

        /// The stored `.thinking` pin value for this role, if any. The chip's saved-state input.
        var thinkingParameterValueRaw: String? {
            modelParameters.last { $0.kind == .thinking }?.valueRaw
        }

        var pinState: PinState {
            guard hasStoredOverride else { return .none }
            if let switchedOffMessage {
                return .switchedOff(message: switchedOffMessage)
            }
            if overrideUnavailable {
                return .unavailable
            }
            if hasCustomOverride {
                return .custom(recommendedDisplayName: recommendedDisplayName)
            }
            return .pinnedToRecommended
        }
    }

    // MARK: - Resolve All

    static func hasStoredOverrides(
        workspaceID: UUID? = nil,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) -> Bool {
        let settingsStore = settingsStore ?? GlobalSettingsStore.shared
        return settingsStore.mcpAgentRoleOverrides(workspaceID: workspaceID)?.isEmpty == false
    }

    /// Returns resolutions for all task label roles in canonical order.
    static func resolutions(
        availability: AgentModelCatalog.AvailabilityContext = .current,
        recommendedAvailability: AgentModelCatalog.AvailabilityContext? = nil,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        workspaceID: UUID? = nil,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) -> [RoleDefaultResolution] {
        let settingsStore = settingsStore ?? GlobalSettingsStore.shared
        let overrides = settingsStore.mcpAgentRoleOverrides(workspaceID: workspaceID)
        let roleModelParameters = settingsStore.mcpAgentRoleModelParameters(workspaceID: workspaceID)
        let recommendationAvailability = recommendedAvailability ?? defaultRecommendedAvailability(from: availability, settingsStore: settingsStore)
        return AgentModelCatalog.TaskLabelKind.allCases.compactMap { kind in
            resolve(
                kind: kind,
                overrides: overrides,
                roleModelParameters: roleModelParameters,
                availability: availability,
                recommendedAvailability: recommendationAvailability,
                codexDynamicModels: codexDynamicModels
            )
        }
    }

    /// Resolve one role's effective selection.
    static func effectiveSelection(
        for role: AgentModelCatalog.TaskLabelKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        recommendedAvailability: AgentModelCatalog.AvailabilityContext? = nil,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil,
        workspaceID: UUID? = nil,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) -> RoleDefaultResolution? {
        let settingsStore = settingsStore ?? GlobalSettingsStore.shared
        let overrides = settingsStore.mcpAgentRoleOverrides(workspaceID: workspaceID)
        return resolve(
            kind: role,
            overrides: overrides,
            roleModelParameters: settingsStore.mcpAgentRoleModelParameters(workspaceID: workspaceID),
            availability: availability,
            recommendedAvailability: recommendedAvailability ?? defaultRecommendedAvailability(from: availability, settingsStore: settingsStore),
            codexDynamicModels: codexDynamicModels
        )
    }

    /// Resolve just the effective normalized selection for runtime role-label resolution.
    static func effectiveNormalizedSelection(
        for role: AgentModelCatalog.TaskLabelKind,
        availability: AgentModelCatalog.AvailabilityContext = .current,
        workspaceID: UUID? = nil,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        effectiveSelection(
            for: role,
            availability: availability,
            workspaceID: workspaceID,
            settingsStore: settingsStore
        )?.effective
    }

    /// What to tell the user if the provider of this role's saved pin is switched off.
    static func switchedOffMessage(for role: AgentModelCatalog.TaskLabelKind, overrides: [String: String]?) -> String? {
        guard let pin = overrides?[role.rawValue].flatMap(AgentModelSelectionID.parse) else { return nil }
        return AgentProviderKind(rawValue: pin.agentRaw)?.switchedOffMessage
    }

    /// Validate an explicit role pin independently of whether a recommended default exists.
    static func executableStoredSelection(
        for role: AgentModelCatalog.TaskLabelKind,
        overrides: [String: String]?,
        roleModelParameters: [String: [ACPModelParameterSelection]]?,
        availability: AgentModelCatalog.AvailabilityContext
    ) -> (selection: AgentModelCatalog.NormalizedAgentSelection, modelParameters: [ACPModelParameterSelection])? {
        guard let overrideRaw = overrides?[role.rawValue],
              let parsed = AgentModelSelectionID.parse(overrideRaw),
              let agent = AgentProviderKind(rawValue: parsed.agentRaw)
        else { return nil }

        // Codex may have dynamic model IDs, so defer its model-level validation. Other
        // providers must still expose the stored model or the stale pin is non-executable.
        let modelIsExecutable = agent == .codexExec
            || AgentModelCatalog.isValid(rawModel: parsed.modelRaw, for: agent, availability: availability)
        guard AgentOperationEligibility.AgentOperation.subAgent.eligibility(
            for: agent,
            available: AgentModelCatalog.isAgentAvailable(agent, availability: availability) && modelIsExecutable
        ).isEligible else { return nil }

        let selection = AgentModelCatalog.NormalizedAgentSelection(agent: agent, modelRaw: parsed.modelRaw)
        // A stored bucket is authoritative only for a valid explicit choice matching its
        // provider and canonical model. Unavailable pins never carry model parameters.
        let modelParameters: [ACPModelParameterSelection] = if let providerID = agent.acpProviderID, let bucket = roleModelParameters?[role.rawValue] {
            ACPModelParameterSelection.selections(
                for: providerID, activeBaseModelRaw: selection.modelRaw, from: bucket
            )
        } else {
            []
        }
        return (selection, modelParameters)
    }

    // MARK: - Mutations

    /// Set a user-selected override for a role. An explicit selection is always
    /// persisted.
    @discardableResult
    static func setSelection(
        _ selection: AgentModelCatalog.NormalizedAgentSelection,
        for role: AgentModelCatalog.TaskLabelKind,
        availability _: AgentModelCatalog.AvailabilityContext = .current,
        scope: AgentModelsEditingScope,
        settingsStore: (any MCPAgentRoleDefaultsStoring)? = nil
    ) -> Bool {
        let settingsStore = settingsStore ?? GlobalSettingsStore.shared
        let selectionID = AgentModelSelectionID(agentRaw: selection.agent.rawValue, modelRaw: selection.modelRaw)
        var overrides = settingsStore.mcpAgentRoleOverrides(scope: scope) ?? [:]
        // An explicit role pick is a durable choice. Do NOT erase it just because it
        // currently equals a transient, availability-dependent recommendation — doing so
        // dropped the override and the role silently drifted to a different model after
        // restart or availability change.
        overrides[role.rawValue] = selectionID.rawValue
        settingsStore.updateMCPAgentRoleOverrides(overrides, scope: scope, commit: true)
        return true
    }

    // MARK: - Private

    private static func defaultRecommendedAvailability(
        from availability: AgentModelCatalog.AvailabilityContext,
        settingsStore: any MCPAgentRoleDefaultsStoring
    ) -> AgentModelCatalog.AvailabilityContext {
        guard let globalStore = settingsStore as? GlobalSettingsStore else {
            return availability
        }
        return availability.filteredForRecommendationProviders(globalStore.globalRecommendationProviderFilter())
    }

    private static func resolve(
        kind: AgentModelCatalog.TaskLabelKind,
        overrides: [String: String]?,
        roleModelParameters: [String: [ACPModelParameterSelection]]?,
        availability: AgentModelCatalog.AvailabilityContext,
        recommendedAvailability: AgentModelCatalog.AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]?
    ) -> RoleDefaultResolution? {
        guard let taskLabel = AgentModelCatalog.taskLabel(for: kind) else { return nil }
        guard let recommended = resolvedRecommendedSelection(
            for: kind,
            recommendedAvailability: recommendedAvailability,
            fallbackAvailability: availability
        ) else {
            return nil
        }

        let recommendedDisplayName = "\(recommended.agent.displayName) \(AgentModelCatalog.displayName(for: recommended.modelRaw, agentKind: recommended.agent, codexDynamicModels: codexDynamicModels))"

        // Check for stored override
        let hasStoredOverride = overrides?[kind.rawValue] != nil
        let storedSelection = executableStoredSelection(
            for: kind,
            overrides: overrides,
            roleModelParameters: roleModelParameters,
            availability: availability
        )
        let effective: AgentModelCatalog.NormalizedAgentSelection
        var hasCustomOverride = false
        var overrideUnavailable = false

        if let storedSelection {
            effective = storedSelection.selection
            hasCustomOverride = (effective != recommended)
        } else {
            effective = recommended
            if hasStoredOverride {
                hasCustomOverride = true
                overrideUnavailable = true
            }
        }

        let effectiveDisplayName = "\(effective.agent.displayName) \(AgentModelCatalog.displayName(for: effective.modelRaw, agentKind: effective.agent, codexDynamicModels: codexDynamicModels))"

        return RoleDefaultResolution(
            role: kind,
            roleLabel: taskLabel.label,
            roleDescription: taskLabel.description,
            recommended: recommended,
            recommendedDisplayName: recommendedDisplayName,
            effective: effective,
            effectiveDisplayName: effectiveDisplayName,
            hasStoredOverride: hasStoredOverride,
            hasCustomOverride: hasCustomOverride,
            overrideUnavailable: overrideUnavailable,
            switchedOffMessage: switchedOffMessage(for: kind, overrides: overrides),
            modelParameters: storedSelection?.modelParameters ?? []
        )
    }

    private static func resolvedRecommendedSelection(
        for role: AgentModelCatalog.TaskLabelKind,
        recommendedAvailability: AgentModelCatalog.AvailabilityContext,
        fallbackAvailability: AgentModelCatalog.AvailabilityContext
    ) -> AgentModelCatalog.NormalizedAgentSelection? {
        // Recommendation filters pick the preferred default when possible, but they should not hide
        // role rows when the app still has selectable agents outside the filtered recommendation set.
        if let recommendation = AgentModelCatalog.resolveTaskLabelKind(role, availability: recommendedAvailability)
            ?? AgentModelCatalog.resolveTaskLabelKind(role, availability: fallbackAvailability)
        {
            return recommendation
        }
        let model = AgentModelCatalog.defaultModelRaw(for: .antigravity, availability: fallbackAvailability)
        guard fallbackAvailability.antigravityAvailable, !model.isEmpty else { return nil }
        return .init(agent: .antigravity, modelRaw: model)
    }
}
