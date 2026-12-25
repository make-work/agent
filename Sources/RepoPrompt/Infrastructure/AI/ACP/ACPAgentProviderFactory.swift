import Foundation
import RepoPromptACPProviders
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSecureStorage
import RepoPromptSettingsCore

enum ACPAgentProviderFactory {
    /// Injectable so tests can supply keys without touching the keychain. Defaults to the
    /// existing `.grokAPI` account via a fresh KeyManager (same pattern as
    /// `ClaudeCodeLaunchEnvironmentResolver`).
    typealias GrokAPIKeyProvider = @Sendable () async throws -> String?

    /// Every Grok Build launch reads its key here, so none can start while Grok Build is switched off.
    static let storedGrokAPIKey: GrokAPIKeyProvider = { try await readGrokAPIKey(accessMode: .interactive) }

    /// For comparing with a running process. Fails where a Keychain prompt would be needed.
    static func storedGrokAPIKeyWithoutPrompt() async throws -> String? {
        try await readGrokAPIKey(accessMode: .nonInteractive(reason: .backgroundAvailabilityCheck))
    }

    private static func readGrokAPIKey(accessMode: KeychainAccessMode) async throws -> String? {
        try GlobalSettingsStore.sharedOptionalFeatures().require(.grokBuild)
        return try await KeyManager().getAPIKey(for: .grok, accessMode: accessMode)
    }

    /// - Parameter grokAPIKeyProvider: resolves the optional stored Grok (xAI) API key for
    ///   `.grokBuild` providers. A thrown error is a configuration failure, not "no key" —
    ///   a missing key is a valid outcome (Grok's own auth.json/config.toml precedence
    ///   still applies).
    static func makeProvider(
        for agentKind: AgentProviderKind,
        modelString: String?,
        grokAPIKeyProvider: GrokAPIKeyProvider = storedGrokAPIKey
    ) async throws -> (any ACPAgentProvider)? {
        try GlobalSettingsStore.sharedOptionalFeatures().require(agentKind.optionalFeature)
        return switch agentKind {
        case .openCode:
            OpenCodeACPAgentProvider(
                config: OpenCodeAgentConfig(
                    modelString: modelString,
                    enableDebugLogging: AgentRuntimeProviderService.enableDebugLogging,
                    toolProfile: .agentMode
                )
            )
        case .cursor:
            CursorACPAgentProvider(
                config: CursorAgentConfig(
                    enableDebugLogging: AgentRuntimeProviderService.enableDebugLogging,
                    modelString: modelString
                )
            )
        case .grokBuild:
            try await GrokBuildACPAgentProvider(
                config: GrokBuildAgentConfig(
                    enableDebugLogging: AgentRuntimeProviderService.enableDebugLogging,
                    modelString: modelString,
                    // The per-run permission binding is authoritative for interactive runs:
                    // `ACPRunRequest.autoApproveAllToolPermissions` already reflects the
                    // effective profile (including .mcpSafeDefaults overrides), so this
                    // config must not OR the global preference back in.
                    alwaysApproveTools: false,
                    apiKey: grokAPIKeyProvider(),
                    backgroundFeatureEnvironment: GrokBuildAgentConfig.managedBackgroundFeatureEnvironment
                )
            )
        case .antigravity:
            AntigravityACPAgentProvider()
        case .devin:
            // No permission input here: the per-run `ACPRunRequest.launchPermissionMode`
            // already reflects the effective profile and is authoritative.
            DevinACPAgentProvider(
                config: DevinAgentConfig(
                    enableDebugLogging: AgentRuntimeProviderService.enableDebugLogging
                )
            )
        case .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible, .codexExec:
            nil
        }
    }
}
