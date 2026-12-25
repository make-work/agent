import RepoPromptACPProviders
import RepoPromptDomainRuntime

extension GrokBuildACPAgentProvider {
    init(
        config: GrokBuildAgentConfig,
        repoPromptMCPConfiguration: RepoPromptMCPServerConfiguration = .repoPrompt,
        launchResolver: GrokBuildACPLaunchResolver = GrokBuildACPLaunchResolver(),
        keyIsCurrent: @escaping @Sendable () -> Bool = { true }
    ) {
        self.init(
            config: config,
            repoPromptMCPConfiguration: repoPromptMCPConfiguration,
            launchResolver: launchResolver,
            toolNames: ACPAppToolNameResolution.current,
            keyIsCurrent: keyIsCurrent
        )
    }
}

extension GrokBuildACPEventNormalizer {
    static func normalize(_ payload: [String: Any]) -> [NormalizedAgentRuntimeEvent] {
        normalize(payload, toolNames: ACPAppToolNameResolution.current)
    }
}
