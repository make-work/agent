import os
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Only concurrent callers share a result. Switching off detaches the old task synchronously,
/// so even an immediate re-enable cannot join it or have its replacement cleared by it.
final class ClaudeAccountProbe: Sendable {
    typealias Status = ClaudeCodeCLIDiagnostics.AccountStatus

    private let current = OSAllocatedUnfairLock<Task<Status, Never>?>(initialState: nil)
    private let operation: @Sendable () async -> Status
    private let onJoin: @Sendable () -> Void

    init(
        onJoin: @escaping @Sendable () -> Void = {},
        operation: @escaping @Sendable () async -> Status = { await ClaudeCodeCLIDiagnostics.accountStatus() }
    ) {
        self.onJoin = onJoin
        self.operation = operation
    }

    func status() async -> Status {
        let (task, joined) = current.withLock { slot -> (Task<Status, Never>?, Bool) in
            guard !Task.isCancelled else { return (nil, false) }
            if let slot { return (slot, true) }
            let task = Task<Status, Never> { [operation] in
                guard !Task.isCancelled else { return .unverified }
                return await operation()
            }
            slot = task
            return (task, false)
        }
        guard let task else { return .unverified }
        if joined { onJoin() }
        let result = await task.value
        current.withLock { if $0 == task { $0 = nil } }
        return task.isCancelled ? .unverified : result
    }

    func invalidate() {
        let old = current.withLock { slot in
            defer { slot = nil }
            return slot
        }
        old?.cancel()
    }
}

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
