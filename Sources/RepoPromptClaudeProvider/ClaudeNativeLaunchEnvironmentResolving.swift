import RepoPromptAIContracts

package protocol ClaudeCodeLaunchEnvironmentResolving: Sendable {
    func resolve(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment

    /// For comparing with a running process. Must not show a Keychain prompt.
    func resolveWithoutPrompt(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment
}

package extension ClaudeCodeLaunchEnvironmentResolving {
    func resolveWithoutPrompt(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment {
        try await resolve(variant: variant, requestedModel: requestedModel)
    }
}
