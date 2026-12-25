//
//  AgentProviderPermissionsSettingsViewModel.swift
//  RepoPrompt
//
//  Focused view model for direct/top-level CLI provider permission controls.
//

import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts

/// Pure value-level projection of provider permission preferences and controls bindings.
/// Reads `UserDefaults`, `AgentPermissionSecureStore`, and `MCPIntegrationHelper` directly so
/// main-actor UI projections never depend synchronously on `@AgentSessionActor` runtime services.
struct AgentProviderControlsProjection {
    let defaults: UserDefaults
    let securePermissions: AgentPermissionSecureStore?

    init(
        defaults: UserDefaults = .standard,
        securePermissions: AgentPermissionSecureStore? = nil
    ) {
        self.defaults = defaults
        self.securePermissions = securePermissions ?? (defaults === UserDefaults.standard ? AgentPermissionSecureStore.shared : nil)
    }

    func topLevelSettingsControlsBinding(
        providerID: AgentProviderBindingID,
        claudeEffortLevel: ClaudeCodeEffortLevel? = nil,
        revision: Int = 0
    ) -> AgentProviderControlsBinding {
        controlsBinding(
            selectedAgent: Self.representativeAgent(for: providerID),
            selectedModelRaw: nil,
            claudeEffortLevel: claudeEffortLevel,
            permissionProfile: .userConfigured,
            isSubagent: false,
            externallyManagedReason: nil,
            forPresentation: false,
            revision: revision
        )
    }

    func controlsBinding(
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String? = nil,
        claudeEffortLevel: ClaudeCodeEffortLevel? = nil,
        permissionProfile: AgentProviderPermissionProfile,
        isSubagent _: Bool,
        externallyManagedReason: String?,
        forPresentation: Bool = true,
        revision: Int = 0
    ) -> AgentProviderControlsBinding {
        let providerID = selectedAgent.providerBindingID
        let documents = forPresentation ? securePermissions?.presentationDocuments(for: providerID) : nil
        let reason = externallyManagedReason ?? (documents?.contains(providerID) == false ? "Loading provider permissions…" : nil)
        let permission = permissionChromeBinding(
            for: providerID,
            profile: permissionProfile,
            externallyManagedReason: reason,
            documents: documents
        )
        return AgentProviderControlsBinding(
            revision: revision,
            selectedAgent: selectedAgent,
            providerID: providerID,
            permission: permission,
            runtimePermission: runtimePermission(for: selectedAgent, profile: permissionProfile, documents: documents),
            codexTools: providerID == .codex
                ? codexToolSettingsBinding(profile: permissionProfile, document: documents.map { $0.codex ?? .failClosedDocument() })
                : nil,
            claudeTools: providerID == .claude
                ? claudeToolSettingsBinding(
                    profile: permissionProfile,
                    selectedAgent: selectedAgent,
                    selectedModelRaw: selectedModelRaw,
                    sessionEffortLevel: claudeEffortLevel,
                    document: documents.map { $0.claude ?? .failClosedDocument() }
                )
                : nil
        )
    }

    static func externallyManagedPermissionReason(
        isSubagent: Bool,
        isMCPControlled: Bool = true,
        permissionProfile: AgentProviderPermissionProfile
    ) -> String? {
        if isSubagent || isMCPControlled {
            switch permissionProfile {
            case .mcpSafeDefaults:
                return "MCP-started agents use the sub-agent Safe Managed permission defaults."
            case .userConfigured:
                return "MCP-started agents inherit your provider-configured permissions. Change the global sub-agent policy before starting an agent."
            case .providerOverride:
                return "MCP-started agents use the Custom per-provider mode selected in Agent Permissions."
            }
        }
        return nil
    }

    static func writePermissionLevel(
        _ id: AgentProviderPermissionLevelID,
        defaults: UserDefaults,
        securePermissions: AgentPermissionSecureStore?
    ) {
        switch id {
        case let .codex(level):
            CodexAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .claude(level):
            ClaudeAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .openCode(level):
            OpenCodeAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .antigravity(level):
            AntigravityAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .cursor(level):
            CursorAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .grokBuild(level):
            GrokBuildAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        case let .devin(level):
            DevinAgentToolPreferences.setPermissionLevel(level, defaults: defaults, secureStore: securePermissions)
        }
    }

    static func writeCodexToolSettingMutation(
        _ mutation: CodexToolSettingMutation,
        defaults: UserDefaults,
        securePermissions: AgentPermissionSecureStore?
    ) {
        switch mutation {
        case let .bashTool(enabled):
            CodexAgentToolPreferences.setBashToolEnabled(enabled, defaults: defaults, secureStore: securePermissions)
        case let .searchTool(enabled):
            CodexAgentToolPreferences.setSearchToolEnabled(enabled, defaults: defaults)
        case let .goalSupport(enabled):
            CodexAgentModeBooleanPreference.goalSupport.setEnabled(enabled, defaults: defaults)
        case let .computerUse(enabled):
            CodexAgentModeBooleanPreference.computerUse.setEnabled(enabled, defaults: defaults)
        case let .reasoningSummaries(enabled):
            CodexAgentModeBooleanPreference.reasoningSummaries.setEnabled(enabled, defaults: defaults)
        case let .memories(enabled):
            CodexAgentModeBooleanPreference.memories.setEnabled(enabled, defaults: defaults)
        case let .apps(enabled):
            CodexAgentModeBooleanPreference.apps.setEnabled(enabled, defaults: defaults)
        case let .plugins(enabled):
            CodexAgentModeBooleanPreference.plugins.setEnabled(enabled, defaults: defaults)
        case let .mcpElicitation(enabled):
            CodexAgentModeBooleanPreference.mcpElicitation.setEnabled(enabled, defaults: defaults)
        case let .toolSuggestions(enabled):
            CodexAgentModeBooleanPreference.toolSuggestions.setEnabled(enabled, defaults: defaults)
        case let .mcpServer(normalizedName, enabled):
            CodexAgentToolPreferences.setMCPServerEnabled(
                normalizedName: normalizedName,
                isEnabled: enabled,
                defaults: defaults,
                secureStore: securePermissions
            )
        }
    }

    static func writeClaudeToolSettingMutation(
        _ mutation: ClaudeToolSettingMutation,
        defaults: UserDefaults,
        securePermissions: AgentPermissionSecureStore?
    ) {
        switch mutation {
        case let .bashTool(enabled):
            ClaudeAgentToolPreferences.setBashToolEnabled(enabled, defaults: defaults, secureStore: securePermissions)
        case let .mcpStrictMode(enabled):
            ClaudeAgentToolPreferences.setMCPStrictModeEnabled(enabled, defaults: defaults, secureStore: securePermissions)
        case let .toolSearch(enabled):
            ClaudeAgentToolPreferences.setToolSearchEnabled(enabled, defaults: defaults)
        case let .agentModePromptDelivery(delivery):
            ClaudeAgentToolPreferences.setAgentModePromptDelivery(delivery, defaults: defaults)
        }
    }

    private func runtimePermission(
        for agent: AgentProviderKind,
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> AgentProviderRuntimePermissionBinding {
        switch agent.providerBindingID {
        case .codex:
            let sandboxMode: CodexAgentToolPreferences.SandboxMode
            let approvalPolicy: CodexAgentToolPreferences.ApprovalPolicy
            let approvalReviewer: CodexAgentToolPreferences.ApprovalReviewer
            switch profile {
            case .userConfigured:
                sandboxMode = documents.map { ($0.codex ?? .failClosedDocument()).sandboxMode() }
                    ?? CodexAgentToolPreferences.sandboxMode(defaults: defaults, secureStore: securePermissions)
                approvalPolicy = documents.map { ($0.codex ?? .failClosedDocument()).approvalPolicy() }
                    ?? CodexAgentToolPreferences.approvalPolicy(defaults: defaults, secureStore: securePermissions)
                approvalReviewer = documents.map { ($0.codex ?? .failClosedDocument()).approvalReviewer() }
                    ?? CodexAgentToolPreferences.approvalReviewer(defaults: defaults, secureStore: securePermissions)
            case .mcpSafeDefaults:
                let level = CodexAgentToolPreferences.PermissionLevel.autoReview
                sandboxMode = level.sandboxMode
                approvalPolicy = level.approvalPolicy
                approvalReviewer = level.approvalReviewer
            case let .providerOverride(.codex(level)):
                sandboxMode = level.sandboxMode
                approvalPolicy = level.approvalPolicy
                approvalReviewer = level.approvalReviewer
            case .providerOverride:
                let level = CodexAgentToolPreferences.PermissionLevel.defaultPermission
                sandboxMode = level.sandboxMode
                approvalPolicy = level.approvalPolicy
                approvalReviewer = level.approvalReviewer
            }
            return AgentProviderRuntimePermissionBinding(
                codexSandboxMode: sandboxMode,
                codexApprovalPolicy: approvalPolicy,
                codexApprovalReviewer: approvalReviewer
            )
        case .claude:
            let permissionMode: String = switch profile {
            case .userConfigured:
                documents.map { ($0.claude ?? .failClosedDocument()).permissionMode() }
                    ?? ClaudeAgentToolPreferences.permissionMode(defaults: defaults, secureStore: securePermissions)
            case .mcpSafeDefaults:
                ClaudeAgentToolPreferences.PermissionLevel.requireApproval.permissionMode
            case let .providerOverride(.claude(level)):
                level.permissionMode
            case .providerOverride:
                ClaudeAgentToolPreferences.PermissionLevel.requireApproval.permissionMode
            }
            return AgentProviderRuntimePermissionBinding(claudePermissionMode: permissionMode)
        case .openCode:
            let level = effectiveOpenCodePermissionLevel(profile: profile, documents: documents)
            return AgentProviderRuntimePermissionBinding(
                acpSessionModeID: level.sessionModeID,
                acceptsPendingACPApprovalWhenActivated: level.acceptsPendingApprovalWhenActivated
            )
        case .antigravity:
            let level = effectiveAntigravityPermissionLevel(profile: profile, documents: documents)
            let modeID = switch level {
            case .default: "default"
            case .autoEdit: "auto_edit"
            case .yolo: "yolo"
            }
            return AgentProviderRuntimePermissionBinding(
                acpSessionModeID: modeID,
                autoApproveAllACPToolPermissions: level == .yolo,
                acceptsPendingACPApprovalWhenActivated: level == .yolo
            )
        case .cursor:
            let level = effectiveCursorPermissionLevel(profile: profile, documents: documents)
            return AgentProviderRuntimePermissionBinding(
                autoApproveAllACPToolPermissions: level.autoApprovesACPToolPermissions,
                acceptsPendingACPApprovalWhenActivated: level.autoApprovesACPToolPermissions
            )
        case .grokBuild:
            let level = effectiveGrokBuildPermissionLevel(profile: profile, documents: documents)
            return AgentProviderRuntimePermissionBinding(
                autoApproveAllACPToolPermissions: level.launchesWithAlwaysApprove,
                acceptsPendingACPApprovalWhenActivated: level.launchesWithAlwaysApprove
            )
        case .devin:
            let level = effectiveDevinPermissionLevel(profile: profile, documents: documents)
            return AgentProviderRuntimePermissionBinding(acpLaunchPermissionMode: level.cliPermissionMode)
        }
    }

    private func permissionChromeBinding(
        for providerID: AgentProviderBindingID,
        profile: AgentProviderPermissionProfile,
        externallyManagedReason: String?,
        documents: AgentPermissionSecureStore.Documents?
    ) -> AgentPermissionChromeBinding {
        switch providerID {
        case .codex:
            let effective = effectiveCodexPermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: CodexAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .codex(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level == .autoReview ? "Codex reviews tool requests automatically before asking you." : nil,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .claude:
            let effective = effectiveClaudePermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: ClaudeAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .claude(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .openCode:
            let effective = effectiveOpenCodePermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: OpenCodeAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .openCode(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .antigravity:
            let effective = effectiveAntigravityPermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: AntigravityAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .antigravity(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .cursor:
            let effective = effectiveCursorPermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: CursorAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .cursor(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .grokBuild:
            let effective = effectiveGrokBuildPermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: GrokBuildAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .grokBuild(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        case .devin:
            let effective = effectiveDevinPermissionLevel(profile: profile, documents: documents)
            return AgentPermissionChromeBinding(
                providerID: providerID,
                displayName: effective.displayName,
                iconName: effective.iconName,
                isWarning: effective.isWarning,
                externallyManagedReason: externallyManagedReason,
                options: DevinAgentToolPreferences.PermissionLevel.allCases.map { level in
                    AgentPermissionOptionBinding(
                        id: .devin(level),
                        title: level.displayName,
                        iconName: level.iconName,
                        detailText: level.detailText,
                        isWarning: level.isWarning,
                        isSelected: level == effective,
                        isEnabled: externallyManagedReason == nil
                    )
                }
            )
        }
    }

    private func codexToolSettingsBinding(
        profile: AgentProviderPermissionProfile,
        document: SecureCodexPermissionDocument?
    ) -> CodexToolSettingsBinding {
        let entries = MCPIntegrationHelper.codexMCPServerEntries()
        var states: [String: Bool] = [:]
        let bashToolEnabled: Bool
        switch profile {
        case .userConfigured, .providerOverride:
            for entry in entries {
                let key = entry.normalizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                states[key] = document.map { CodexAgentToolPreferences.mcpServerEnabled(normalizedName: entry.normalizedName, document: $0) }
                    ?? CodexAgentToolPreferences.mcpServerEnabled(
                        normalizedName: entry.normalizedName,
                        defaults: defaults,
                        secureStore: securePermissions
                    )
            }
            bashToolEnabled = document.map { $0.bashToolEnabled ?? false }
                ?? CodexAgentToolPreferences.bashToolEnabled(defaults: defaults, secureStore: securePermissions)
        case .mcpSafeDefaults:
            for entry in entries {
                let key = entry.normalizedName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                states[key] = false
            }
            bashToolEnabled = true
        }
        return CodexToolSettingsBinding(
            bashToolEnabled: bashToolEnabled,
            searchToolEnabled: CodexAgentToolPreferences.searchToolEnabled(defaults: defaults),
            goalSupportEnabled: CodexAgentModeBooleanPreference.goalSupport.isEnabled(defaults: defaults),
            computerUseEnabled: CodexAgentModeBooleanPreference.computerUse.isEnabled(defaults: defaults),
            reasoningSummariesEnabled: CodexAgentModeBooleanPreference.reasoningSummaries.isEnabled(defaults: defaults),
            memoriesEnabled: CodexAgentModeBooleanPreference.memories.isEnabled(defaults: defaults),
            appsEnabled: CodexAgentModeBooleanPreference.apps.isEnabled(defaults: defaults),
            pluginsEnabled: CodexAgentModeBooleanPreference.plugins.isEnabled(defaults: defaults),
            mcpElicitationEnabled: CodexAgentModeBooleanPreference.mcpElicitation.isEnabled(defaults: defaults),
            toolSuggestionsEnabled: CodexAgentModeBooleanPreference.toolSuggestions.isEnabled(defaults: defaults),
            mcpServerEntries: entries,
            mcpServerStatesByNormalizedName: states
        )
    }

    private func claudeToolSettingsBinding(
        profile: AgentProviderPermissionProfile,
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String?,
        sessionEffortLevel: ClaudeCodeEffortLevel?,
        document: SecureClaudePermissionDocument?
    ) -> ClaudeToolSettingsBinding {
        let effortLevel = sessionEffortLevel ?? {
            guard let selectedModelRaw else {
                return ClaudeAgentToolPreferences.effortLevel(defaults: defaults)
            }
            return ClaudeAgentToolPreferences.effortLevel(
                forModelRaw: selectedModelRaw,
                agentKind: selectedAgent,
                defaults: defaults
            )
        }()
        switch profile {
        case .userConfigured, .providerOverride:
            return ClaudeToolSettingsBinding(
                bashToolEnabled: document.map { $0.bashToolEnabled ?? false }
                    ?? ClaudeAgentToolPreferences.bashToolEnabled(defaults: defaults, secureStore: securePermissions),
                mcpStrictModeEnabled: document.map { $0.mcpStrictModeEnabled ?? true }
                    ?? ClaudeAgentToolPreferences.mcpStrictModeEnabled(defaults: defaults, secureStore: securePermissions),
                toolSearchEnabled: ClaudeAgentToolPreferences.toolSearchEnabled(defaults: defaults),
                effortLevel: effortLevel,
                agentModePromptDelivery: ClaudeAgentToolPreferences.agentModePromptDelivery(defaults: defaults)
            )
        case .mcpSafeDefaults:
            return ClaudeToolSettingsBinding(
                bashToolEnabled: false,
                mcpStrictModeEnabled: true,
                toolSearchEnabled: ClaudeAgentToolPreferences.toolSearchEnabled(defaults: defaults),
                effortLevel: effortLevel,
                agentModePromptDelivery: ClaudeAgentToolPreferences.agentModePromptDelivery(defaults: defaults)
            )
        }
    }

    private func effectiveCodexPermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> CodexAgentToolPreferences.PermissionLevel {
        profile.codexPermissionLevel(loadUserConfigured: {
            documents.map { ($0.codex ?? .failClosedDocument()).permissionLevel() }
                ?? CodexAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveClaudePermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> ClaudeAgentToolPreferences.PermissionLevel {
        profile.claudePermissionLevel(loadUserConfigured: {
            documents.map { ($0.claude ?? .failClosedDocument()).permissionLevel() }
                ?? ClaudeAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveOpenCodePermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> OpenCodeAgentToolPreferences.PermissionLevel {
        profile.openCodePermissionLevel(loadUserConfigured: {
            documents.map { ($0.openCode ?? .failClosedDocument()).permissionLevel() }
                ?? OpenCodeAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveAntigravityPermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> AntigravityAgentToolPreferences.PermissionLevel {
        profile.antigravityPermissionLevel(loadUserConfigured: {
            documents.map { ($0.antigravity ?? .failClosedDocument()).permissionLevel() }
                ?? AntigravityAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveCursorPermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> CursorAgentToolPreferences.PermissionLevel {
        profile.cursorPermissionLevel(loadUserConfigured: {
            documents.map { ($0.cursor ?? .failClosedDocument()).permissionLevel() }
                ?? CursorAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveGrokBuildPermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> GrokBuildAgentToolPreferences.PermissionLevel {
        profile.grokBuildPermissionLevel(loadUserConfigured: {
            documents.map { ($0.grokBuild ?? .failClosedDocument()).permissionLevel() }
                ?? GrokBuildAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        })
    }

    private func effectiveDevinPermissionLevel(
        profile: AgentProviderPermissionProfile,
        documents: AgentPermissionSecureStore.Documents?
    ) -> DevinAgentToolPreferences.PermissionLevel {
        profile.devinPermissionLevel(
            userConfigured: documents.map { ($0.devin ?? .failClosedDocument()).permissionLevel() }
                ?? DevinAgentToolPreferences.permissionLevel(defaults: defaults, secureStore: securePermissions)
        )
    }

    private static func representativeAgent(for providerID: AgentProviderBindingID) -> AgentProviderKind {
        switch providerID {
        case .codex: .codexExec
        case .claude: .claudeCode
        case .openCode: .openCode
        case .cursor: .cursor
        case .grokBuild: .grokBuild
        case .antigravity: .antigravity
        case .devin: .devin
        }
    }
}

@MainActor
final class AgentProviderPermissionsSettingsViewModel: ObservableObject {
    /// Bumps on provider-native mutations or external secure-store changes so SwiftUI
    /// re-reads preference helpers, summaries, and controls snapshots.
    @Published private(set) var revision: Int = 0

    let defaults: UserDefaults
    let bindingService: AgentModeProviderBindingService?
    let securePermissions: AgentPermissionSecureStore?
    let diagnostics: AgentPermissionStorageDiagnosticsViewModel

    private let notificationCenter: NotificationCenter
    private var cancellables: Set<AnyCancellable> = []

    /// Fired after each provider-native mutation. Production wiring calls
    /// `AgentModeViewModel.providerPreferenceDidChange(_:)` so active sessions refresh.
    var onProviderPreferenceChanged: ((AgentProviderBindingID) -> Void)?
    /// Specialised hook for Claude effort-level changes. When provided, setting the
    /// effort level delegates end-to-end to this closure so active Claude sessions pick
    /// up the new effort via the existing AgentModeViewModel scheduling path.
    var onClaudeEffortLevelChanged: ((ClaudeCodeEffortLevel) -> Void)?
    var claudeEffortLevelProvider: (() -> ClaudeCodeEffortLevel?)?

    init(
        defaults: UserDefaults = .standard,
        bindingService: AgentModeProviderBindingService? = nil,
        securePermissions: AgentPermissionSecureStore? = nil,
        diagnostics: AgentPermissionStorageDiagnosticsViewModel? = nil,
        notificationCenter: NotificationCenter = .default,
        onProviderPreferenceChanged: ((AgentProviderBindingID) -> Void)? = nil,
        claudeEffortLevelProvider: (() -> ClaudeCodeEffortLevel?)? = nil,
        onClaudeEffortLevelChanged: ((ClaudeCodeEffortLevel) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.bindingService = bindingService
        let resolvedSecure: AgentPermissionSecureStore? = if let securePermissions {
            securePermissions
        } else if let fromBinding = bindingService?.preferences.securePermissions {
            fromBinding
        } else if defaults === UserDefaults.standard {
            AgentPermissionSecureStore.shared
        } else {
            nil
        }
        self.securePermissions = resolvedSecure
        self.diagnostics = diagnostics ?? AgentPermissionStorageDiagnosticsViewModel(
            securePermissions: resolvedSecure,
            notificationCenter: notificationCenter
        )
        self.notificationCenter = notificationCenter
        self.onProviderPreferenceChanged = onProviderPreferenceChanged
        self.onClaudeEffortLevelChanged = onClaudeEffortLevelChanged
        self.claudeEffortLevelProvider = claudeEffortLevelProvider
        subscribeToSecureStoreChanges()
    }

    var storageDiagnostics: [AgentPermissionStorageDiagnostic] {
        diagnostics.storageDiagnostics
    }

    var isSecurePermissionStorageDegraded: Bool {
        diagnostics.isSecurePermissionStorageDegraded
    }

    struct DirectProviderPermissionSummary: Equatable {
        let label: String
        let levelTitle: String
        let isWarning: Bool

        var text: String {
            "\(label): \(levelTitle)"
        }
    }

    /// Lightweight one-line summary of a provider's effective direct-agent permission level
    /// without reading MCP server configs from disk.
    func directPermissionSummary(for providerID: AgentProviderBindingID) -> DirectProviderPermissionSummary {
        _ = revision
        let resolvedDefaults = bindingService?.preferences.defaults ?? defaults
        let resolvedSecure = bindingService?.preferences.securePermissions ?? securePermissions
        let label = (providerID == .codex || providerID == .claude)
            ? "Permissions & Runtime"
            : "Permissions"
        let level: AgentProviderPermissionLevelID = switch providerID {
        case .codex:
            .codex(CodexAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .claude:
            .claude(ClaudeAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .openCode:
            .openCode(OpenCodeAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .antigravity:
            .antigravity(AntigravityAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .cursor:
            .cursor(CursorAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .grokBuild:
            .grokBuild(GrokBuildAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        case .devin:
            .devin(DevinAgentToolPreferences.permissionLevel(defaults: resolvedDefaults, secureStore: resolvedSecure))
        }
        return DirectProviderPermissionSummary(
            label: label,
            levelTitle: level.displayName,
            isWarning: level.isWarning
        )
    }

    /// Provider-native controls snapshot for editable direct-agent settings rows.
    /// Returns `nil` when the VM was constructed without a binding service (preview /
    /// unit-test fallback contexts).
    func controlsBinding(for providerID: AgentProviderBindingID) -> AgentProviderControlsBinding? {
        guard bindingService != nil else { return nil }
        let currentRevision = revision
        return AgentProviderControlsProjection(
            defaults: defaults,
            securePermissions: securePermissions
        ).topLevelSettingsControlsBinding(
            providerID: providerID,
            claudeEffortLevel: providerID == .claude ? claudeEffortLevelProvider?() : nil,
            revision: currentRevision
        )
    }

    func summaries(
        availability: AgentModelCatalog.AvailabilityContext
    ) -> [AgentPermissionCapabilitySummary] {
        _ = revision
        return AgentPermissionCapabilitySummaryBuilder(
            defaults: defaults,
            securePermissions: securePermissions
        ).summaries(profile: .userConfigured, availability: availability)
    }

    func setPermissionLevel(_ id: AgentProviderPermissionLevelID) {
        AgentProviderControlsProjection.writePermissionLevel(
            id,
            defaults: defaults,
            securePermissions: securePermissions
        )
        let providerID = id.providerID
        if let bindingService {
            Task { await bindingService.w25BumpRevision(for: providerID) }
        }
        finalizeProviderMutation(for: providerID)
    }

    func applyCodexToolSettingMutation(_ mutation: CodexToolSettingMutation) {
        AgentProviderControlsProjection.writeCodexToolSettingMutation(
            mutation,
            defaults: defaults,
            securePermissions: securePermissions
        )
        if let bindingService {
            Task { await bindingService.w25BumpRevision(for: .codex) }
        }
        finalizeProviderMutation(for: .codex)
    }

    func applyClaudeToolSettingMutation(_ mutation: ClaudeToolSettingMutation) {
        AgentProviderControlsProjection.writeClaudeToolSettingMutation(
            mutation,
            defaults: defaults,
            securePermissions: securePermissions
        )
        if let bindingService {
            Task { await bindingService.w25BumpRevision(for: .claude) }
        }
        finalizeProviderMutation(for: .claude)
    }

    func setClaudeEffortLevel(_ level: ClaudeCodeEffortLevel) {
        if let onClaudeEffortLevelChanged {
            onClaudeEffortLevelChanged(level)
            diagnostics.refresh()
            revision &+= 1
            return
        }
        ClaudeAgentToolPreferences.setEffortLevel(level, defaults: defaults)
        if let bindingService {
            Task { await bindingService.w25BumpRevision(for: .claude) }
        }
        finalizeProviderMutation(for: .claude)
    }

    private func finalizeProviderMutation(for providerID: AgentProviderBindingID) {
        diagnostics.refresh()
        // Whether healthy or degraded, re-publish so views re-read the effective secure
        // values. When a secure write failed, helpers fail closed to safe/previous values.
        revision &+= 1
        onProviderPreferenceChanged?(providerID)
    }

    private func subscribeToSecureStoreChanges() {
        notificationCenter.publisher(for: .agentPermissionSecureStoreDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handleSecureStoreDidChange()
            }
            .store(in: &cancellables)
    }

    private func handleSecureStoreDidChange() {
        diagnostics.refresh()
        revision &+= 1
    }
}
