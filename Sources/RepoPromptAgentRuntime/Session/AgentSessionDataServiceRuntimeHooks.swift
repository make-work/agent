import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts

/// Opaque durable-deletion attempt token bridged between `AgentSessionDataService`
/// and the process-owned deletion registry installed at app composition.
package struct AgentSessionDurableDeletionToken: Sendable {
    package let rawValue: any Sendable

    package init(_ rawValue: any Sendable) {
        self.rawValue = rawValue
    }
}

/// Process-composition callbacks injected into `AgentSessionDataService` so the
/// persistence actor remains app-free in `RepoPromptAgentRuntime`.
package struct AgentSessionDataServiceRuntimeHooks: Sendable {
    package let normalizePersistedSelection: @Sendable (_ agentRaw: String?, _ modelRaw: String?) -> AgentNormalizedSelection
    package let defaultWorktreeMergeReconciliationHooks: @Sendable () -> AgentSessionWorktreeMergeReconciliationHooks
    package let beginDurableDeletion: @Sendable (
        _ sessionID: UUID,
        _ origin: AgentSessionDeletionOrigin,
        _ admissionIsCurrent: (@AgentSessionActor @Sendable () throws -> Bool)?
    ) async throws -> AgentSessionDurableDeletionToken
    package let didFailDurableDeletion: @Sendable (_ token: AgentSessionDurableDeletionToken) async -> Void
    package let didCommitDurableDeletion: @Sendable (_ token: AgentSessionDurableDeletionToken, _ fileRemoved: Bool?) async -> Void
    package let isOracleIdleForDeletion: @AgentSessionActor @Sendable (_ sessionID: UUID) -> Bool
    package let closeAllOracleInvocations: @AgentSessionActor @Sendable (_ sessionID: UUID) -> Task<Void, Never>
    package let removeIdleDeletedOracleSession: @AgentSessionActor @Sendable (_ sessionID: UUID) -> Void
    package let removeSettledOracleSession: @AgentSessionActor @Sendable (_ sessionID: UUID) -> Void

    package init(
        normalizePersistedSelection: @escaping @Sendable (_ agentRaw: String?, _ modelRaw: String?) -> AgentNormalizedSelection = { agentRaw, modelRaw in
            AgentNormalizedSelection(
                agent: agentRaw.flatMap(AgentProviderKind.init(rawValue:)) ?? .claudeCode,
                modelRaw: modelRaw ?? ""
            )
        },
        defaultWorktreeMergeReconciliationHooks: @escaping @Sendable () -> AgentSessionWorktreeMergeReconciliationHooks = {
            AgentSessionWorktreeMergeReconciliationHooks { _ in
                AgentSessionWorktreeMergeReconciliationInspection(
                    targetMergeInProgress: false,
                    targetHead: nil,
                    conflictFiles: [],
                    previewArtifactsAvailable: false,
                    previewFingerprintsMatch: true
                )
            }
        },
        beginDurableDeletion: @escaping @Sendable (
            _ sessionID: UUID,
            _ origin: AgentSessionDeletionOrigin,
            _ admissionIsCurrent: (@AgentSessionActor @Sendable () throws -> Bool)?
        ) async throws -> AgentSessionDurableDeletionToken = { _, _, admissionIsCurrent in
            if let admissionIsCurrent {
                let current = try await AgentSessionActor.run { try admissionIsCurrent() }
                if !current { throw AgentSessionDestructiveCommitRefused() }
            }
            return AgentSessionDurableDeletionToken(UUID())
        },
        didFailDurableDeletion: @escaping @Sendable (_ token: AgentSessionDurableDeletionToken) async -> Void = { _ in },
        didCommitDurableDeletion: @escaping @Sendable (_ token: AgentSessionDurableDeletionToken, _ fileRemoved: Bool?) async -> Void = { _, _ in },
        isOracleIdleForDeletion: @escaping @AgentSessionActor @Sendable (_ sessionID: UUID) -> Bool = { _ in true },
        closeAllOracleInvocations: @escaping @AgentSessionActor @Sendable (_ sessionID: UUID) -> Task<Void, Never> = { _ in Task {} },
        removeIdleDeletedOracleSession: @escaping @AgentSessionActor @Sendable (_ sessionID: UUID) -> Void = { _ in },
        removeSettledOracleSession: @escaping @AgentSessionActor @Sendable (_ sessionID: UUID) -> Void = { _ in }
    ) {
        self.normalizePersistedSelection = normalizePersistedSelection
        self.defaultWorktreeMergeReconciliationHooks = defaultWorktreeMergeReconciliationHooks
        self.beginDurableDeletion = beginDurableDeletion
        self.didFailDurableDeletion = didFailDurableDeletion
        self.didCommitDurableDeletion = didCommitDurableDeletion
        self.isOracleIdleForDeletion = isOracleIdleForDeletion
        self.closeAllOracleInvocations = closeAllOracleInvocations
        self.removeIdleDeletedOracleSession = removeIdleDeletedOracleSession
        self.removeSettledOracleSession = removeSettledOracleSession
    }

    private static let storage = Storage()

    package static var current: Self {
        storage.snapshot()
    }

    package static func install(_ hooks: Self) {
        storage.install(hooks)
    }

    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var hooks = AgentSessionDataServiceRuntimeHooks()

        func snapshot() -> AgentSessionDataServiceRuntimeHooks {
            lock.lock()
            defer { lock.unlock() }
            return hooks
        }

        func install(_ hooks: AgentSessionDataServiceRuntimeHooks) {
            lock.lock()
            self.hooks = hooks
            lock.unlock()
        }
    }
}
