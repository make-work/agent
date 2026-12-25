import RepoPromptAIContracts

package protocol ClaudeCodeLaunchEnvironmentResolving: Sendable {
    func resolve(
        variant: ClaudeCodeRuntimeVariant,
        requestedModel: String?
    ) async throws -> ClaudeCompatiblePluginLaunchEnvironment

    /// Grows whenever the key this variant launches with is deleted.
    func keyDeletions(for variant: ClaudeCodeRuntimeVariant) -> Int
}

package extension ClaudeCodeLaunchEnvironmentResolving {
    func keyDeletions(for _: ClaudeCodeRuntimeVariant) -> Int {
        0
    }
}
