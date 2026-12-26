import Foundation
import os
import RepoPromptAgentRuntime

/// Qualifies transcript presentation facts by owner, tab, session object, binding
/// incarnation and transition. Presentation-only; never an authorization token.
struct AgentSessionPresentationScope: Equatable, Sendable {
    let owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner
    let tabID: UUID
    let sessionIdentity: ObjectIdentifier?
    let binding: AgentPersistentSessionBindingIdentity?
    let bindingTransitionGeneration: UInt64
}

struct AgentPersistedLoadAttempt: Equatable, Sendable {
    let scope: AgentSessionPresentationScope
    let attemptID: UUID
    let sourceItemsRevision: Int
    /// The loader's existing commit fence for this bound attempt (never a new authority).
    let commitToken: AgentPersistedHydrationCommitToken?
    /// The settled attempt an explicit Retry admitted this replacement for.
    let retriedAttemptID: UUID?

    init(
        scope: AgentSessionPresentationScope,
        attemptID: UUID,
        sourceItemsRevision: Int,
        commitToken: AgentPersistedHydrationCommitToken? = nil,
        retriedAttemptID: UUID? = nil
    ) {
        self.scope = scope
        self.attemptID = attemptID
        self.sourceItemsRevision = sourceItemsRevision
        self.commitToken = commitToken
        self.retriedAttemptID = retriedAttemptID
    }
}

enum AgentPersistedLoadExit: Equatable, Sendable {
    case payloadApplied
    case missingPayload
    case loadFailed
    case cancelled
    case sourceRevisionSuperseded
    case persistenceSuppressed
}

struct AgentMissingPayloadOrigin: Equatable, Sendable {
    let writer: AgentSessionRuntimeStore.WriterIdentity
    let directory: URL
    let document: URL

    init(writer: AgentSessionRuntimeStore.WriterIdentity, directory: URL, document: URL) {
        self.writer = writer
        self.directory = directory.standardizedFileURL
        self.document = document.standardizedFileURL
    }

    init(writer: AgentSessionRuntimeStore.WriterIdentity, workspace: some AgentSessionWorkspaceTarget, document: URL) {
        self.init(
            writer: writer,
            directory: WorkspaceSessionSidecarMigration.workspaceDirectory(
                for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
            ),
            document: document
        )
    }
}

struct AgentSessionPresentationRecord: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case notStarted
        case loading(AgentPersistedLoadAttempt)
        case settled(AgentPersistedLoadAttempt, AgentPersistedLoadExit)
    }

    let scope: AgentSessionPresentationScope
    let phase: Phase
    var missingOrigin: AgentMissingPayloadOrigin?

    var attempt: AgentPersistedLoadAttempt? {
        switch phase {
        case .notStarted: nil
        case let .loading(attempt), let .settled(attempt, _): attempt
        }
    }
}

/// One current record per tab. A producer may unwind after its record has been
/// replaced, but only the current attempt may publish a restoration outcome.
/// Lock-backed so `@MainActor` views/ViewModels and `@AgentSessionActor` runtime
/// restoration helpers share a single race-free authority without cross-actor hops.
final class AgentTranscriptRestorationStore: @unchecked Sendable {
    struct Producer: Sendable {
        let attempt: AgentPersistedLoadAttempt
        let task: Task<Void, Never>
    }

    private struct State: Sendable {
        var records: [UUID: AgentSessionPresentationRecord] = [:]
        var producers: [UUID: Producer] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var records: [UUID: AgentSessionPresentationRecord] {
        lock.withLock(\.records)
    }

    func record(for tabID: UUID) -> AgentSessionPresentationRecord? {
        lock.withLock { $0.records[tabID] }
    }

    func producer(for tabID: UUID) -> Producer? {
        lock.withLock { $0.producers[tabID] }
    }

    func expectSavedBinding(in scope: AgentSessionPresentationScope) {
        lock.withLock { $0.records[scope.tabID] = .init(scope: scope, phase: .notStarted) }
    }

    func admit(
        in scope: AgentSessionPresentationScope,
        commitToken: AgentPersistedHydrationCommitToken,
        sourceItemsRevision: Int,
        retriedAttemptID: UUID?
    ) -> AgentPersistedLoadAttempt {
        let attempt = AgentPersistedLoadAttempt(
            scope: scope, attemptID: UUID(), sourceItemsRevision: sourceItemsRevision,
            commitToken: commitToken, retriedAttemptID: retriedAttemptID
        )
        lock.withLock { $0.records[scope.tabID] = .init(scope: scope, phase: .loading(attempt)) }
        return attempt
    }

    func trackProducer(_ task: Task<Void, Never>, attempt: AgentPersistedLoadAttempt) {
        lock.withLock { state in
            guard state.records[attempt.scope.tabID]?.phase == .loading(attempt) else { return }
            state.producers[attempt.scope.tabID] = .init(attempt: attempt, task: task)
        }
    }

    func finishProducer(_ task: Task<Void, Never>, tabID: UUID) {
        lock.withLock { state in
            if state.producers[tabID]?.task == task { state.producers[tabID] = nil }
        }
    }

    @discardableResult
    func settle(_ attempt: AgentPersistedLoadAttempt, exit: AgentPersistedLoadExit, missingOrigin: AgentMissingPayloadOrigin? = nil) -> Bool {
        let scope = attempt.scope
        return lock.withLock { state in
            guard state.records[scope.tabID]?.phase == .loading(attempt) else { return false }
            state.records[scope.tabID] = .init(scope: scope, phase: .settled(attempt, exit), missingOrigin: missingOrigin)
            return true
        }
    }

    func invalidateBinding(for tabID: UUID) {
        lock.withLock { $0.records[tabID] = nil }
    }

    func removeTab(_ tabID: UUID) {
        lock.withLock { state in
            state.records[tabID] = nil
            state.producers[tabID] = nil
        }
    }

    func removeAll() {
        lock.withLock { state in
            state.records.removeAll()
            state.producers.removeAll()
        }
    }
}
