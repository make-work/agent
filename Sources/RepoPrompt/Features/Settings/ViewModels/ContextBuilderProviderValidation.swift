import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// A nil scope checks every startup hint. Later passes check only re-enabled connections
/// and the checks interrupted by another switch change.
struct ContextBuilderProviderValidation {
    static let providers: Set<AgentProviderKind> = [.codexExec, .claudeCode, .openCode, .cursor, .grokBuild]
    let rechecks: Set<AgentProviderKind>?
    let task: Task<Void, Never>

    static func changedProviders(from old: OptionalFeatureSnapshot, to new: OptionalFeatureSnapshot) -> Set<AgentProviderKind> {
        providers.filter { provider in
            guard let feature = provider.optionalFeature else { return false }
            return old.isOn(feature) != new.isOn(feature)
        }
    }

    static func check(
        _ targets: Set<AgentProviderKind>, verifyBinary: Bool, settings: APISettingsViewModel
    ) async -> [AgentProviderKind: Bool] {
        async let claude = settings.probeCachedClaudeCodeConnection(
            ifNeeded: targets.contains(.claudeCode), verifyBinaryForCompatibleBackends: verifyBinary
        )
        async let codex = settings.probeCachedCodexConnection(ifNeeded: targets.contains(.codexExec))
        async let openCode = settings.probeCachedOpenCodeConnection(ifNeeded: targets.contains(.openCode))
        async let cursor = settings.probeCachedCursorConnection(ifNeeded: targets.contains(.cursor))
        async let grokBuild = settings.probeCachedGrokBuildConnection(ifNeeded: targets.contains(.grokBuild))
        return await [.claudeCode: claude, .codexExec: codex, .openCode: openCode, .cursor: cursor, .grokBuild: grokBuild]
    }
}
