import Foundation
import RepoPromptSettingsCore

/// Centralizes Codex Agent Mode boolean preferences that use GlobalSettingsStore in
/// app-standard contexts and legacy UserDefaults shims in injected-defaults tests.
enum CodexAgentModeBooleanPreference {
    case goalSupport
    case computerUse
    case reasoningSummaries
    case memories
    case apps
    case plugins
    case mcpElicitation
    case toolSuggestions

    func isEnabled(defaults: UserDefaults) -> Bool {
        if defaults === UserDefaults.standard {
            return isEnabledInGlobalSettingsStore()
        }
        switch self {
        case .goalSupport:
            return CodexGoalSupport.isEnabled(defaults: defaults)
        case .computerUse:
            return CodexComputerUseWorkflow.isEnabled(defaults: defaults)
        case .reasoningSummaries:
            return CodexReasoningSummaries.isEnabled(defaults: defaults)
        case .memories:
            return CodexMemories.isEnabled(defaults: defaults)
        case .apps:
            return CodexCapabilityPreference.apps.isEnabled(defaults: defaults)
        case .plugins:
            return CodexCapabilityPreference.plugins.isEnabled(defaults: defaults)
        case .mcpElicitation:
            return CodexCapabilityPreference.mcpElicitation.isEnabled(defaults: defaults)
        case .toolSuggestions:
            return CodexCapabilityPreference.toolSuggestions.isEnabled(defaults: defaults)
        }
    }

    func setEnabled(_ enabled: Bool, injectedDefaults defaults: UserDefaults) {
        precondition(defaults !== UserDefaults.standard)
        switch self {
        case .goalSupport:
            CodexGoalSupport.setEnabled(enabled, defaults: defaults)
        case .computerUse:
            CodexComputerUseWorkflow.setEnabled(enabled, defaults: defaults)
        case .reasoningSummaries:
            CodexReasoningSummaries.setEnabled(enabled, defaults: defaults)
        case .memories:
            CodexMemories.setEnabled(enabled, defaults: defaults)
        case .apps:
            CodexCapabilityPreference.apps.setEnabled(enabled, defaults: defaults)
        case .plugins:
            CodexCapabilityPreference.plugins.setEnabled(enabled, defaults: defaults)
        case .mcpElicitation:
            CodexCapabilityPreference.mcpElicitation.setEnabled(enabled, defaults: defaults)
        case .toolSuggestions:
            CodexCapabilityPreference.toolSuggestions.setEnabled(enabled, defaults: defaults)
        }
    }

    private func isEnabledInGlobalSettingsStore() -> Bool {
        let settings = GlobalSettingsStore.sharedSessionSettings()
        switch self {
        case .goalSupport:
            return CodexGoalSupport.isEnabled(persistedValue: settings.codexGoalSupportEnabledStored)
        case .computerUse:
            return CodexComputerUseWorkflow.isEnabled(persistedValue: settings.codexComputerUseEnabledStored)
        case .reasoningSummaries:
            return CodexReasoningSummaries.isEnabled(persistedValue: settings.codexReasoningSummariesEnabledStored)
        case .memories:
            return CodexMemories.isEnabled(persistedValue: settings.codexMemoriesEnabledStored)
        case .apps:
            return CodexCapabilityPreference.isEnabled(persistedValue: settings.codexAppsEnabledStored)
        case .plugins:
            return CodexCapabilityPreference.isEnabled(persistedValue: settings.codexPluginsEnabledStored)
        case .mcpElicitation:
            return CodexCapabilityPreference.isEnabled(persistedValue: settings.codexMCPElicitationEnabledStored)
        case .toolSuggestions:
            return CodexCapabilityPreference.isEnabled(persistedValue: settings.codexToolSuggestionsEnabledStored)
        }
    }

    @MainActor
    func setEnabledInGlobalSettingsStore(_ enabled: Bool) {
        switch self {
        case .goalSupport:
            GlobalSettingsStore.shared.setCodexGoalSupportEnabled(enabled)
        case .computerUse:
            GlobalSettingsStore.shared.setCodexComputerUseEnabled(enabled)
        case .reasoningSummaries:
            GlobalSettingsStore.shared.setCodexReasoningSummariesEnabled(enabled)
        case .memories:
            GlobalSettingsStore.shared.setCodexMemoriesEnabled(enabled)
        case .apps:
            GlobalSettingsStore.shared.setCodexAppsEnabled(enabled)
        case .plugins:
            GlobalSettingsStore.shared.setCodexPluginsEnabled(enabled)
        case .mcpElicitation:
            GlobalSettingsStore.shared.setCodexMCPElicitationEnabled(enabled)
        case .toolSuggestions:
            GlobalSettingsStore.shared.setCodexToolSuggestionsEnabled(enabled)
        }
    }
}

extension CodexToolSettingMutation {
    var booleanPreference: (preference: CodexAgentModeBooleanPreference, enabled: Bool)? {
        switch self {
        case let .goalSupport(enabled): (.goalSupport, enabled)
        case let .computerUse(enabled): (.computerUse, enabled)
        case let .reasoningSummaries(enabled): (.reasoningSummaries, enabled)
        case let .memories(enabled): (.memories, enabled)
        case let .apps(enabled): (.apps, enabled)
        case let .plugins(enabled): (.plugins, enabled)
        case let .mcpElicitation(enabled): (.mcpElicitation, enabled)
        case let .toolSuggestions(enabled): (.toolSuggestions, enabled)
        case .bashTool, .searchTool, .mcpServer: nil
        }
    }
}
