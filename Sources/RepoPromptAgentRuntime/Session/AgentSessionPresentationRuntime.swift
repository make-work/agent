import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// In-memory projection scope; no persisted or reflected type identity is changed.
package enum AgentSessionPresentationRefreshScope: String, Equatable, Hashable, Sendable {
    case full
    case transcriptRuntime
    case runtimeMetrics
}

package enum AgentSessionHydrationProjection {
    case sortDate(Date?)
    case restored(AgentSessionIndexEntry)
}

package extension AgentSessionRuntimeStore {
    /// Lock-backed synchronous observers registered from any actor without hopping to `@AgentSessionActor`.
    internal struct SyncObservers {
        var liveState: [UUID: @Sendable () -> Void] = [:]
        var invalidations: [UUID: @Sendable (UUID) -> Void] = [:]
    }

    /// Store-wide invalidation for readers that have no presentation attachment to the writer.
    internal struct WriterChanges {
        fileprivate let subject = PassthroughSubject<Set<UUID>, Never>()
        fileprivate let immediate = PassthroughSubject<UUID, Never>()
        fileprivate let liveState = PassthroughSubject<Void, Never>()
        fileprivate var pending: Set<UUID> = []
        fileprivate var changeContinuations: [UUID: AsyncStream<Set<UUID>>.Continuation] = [:]
        fileprivate var liveStateContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]
        fileprivate var indexCommitTokens: [UUID: AnyCancellable] = [:]
    }

    var writerRunStateChanges: AnyPublisher<Set<UUID>, Never> {
        writerChanges.subject.eraseToAnyPublisher()
    }

    /// Lightweight signal for live-state metadata changes that do not alter `runState`
    /// (e.g. back-to-back pending interactions or a new turn while already active).
    var writerLiveStateChanges: AnyPublisher<Void, Never> {
        writerChanges.liveState.eraseToAnyPublisher()
    }

    func notifyWriterLiveStateChanged() {
        writerChanges.liveState.send(())
        for continuation in writerChanges.liveStateContinuations.values {
            continuation.yield(())
        }
        let observers = syncObservers.withLock { Array($0.liveState.values) }
        for observer in observers {
            observer()
        }
    }

    /// Synchronously observe writer live-state changes from any actor without a startup Task race.
    nonisolated func addWriterLiveStateObserver(_ observer: @escaping @Sendable () -> Void) -> AnyCancellable {
        let id = UUID()
        syncObservers.withLock { $0.liveState[id] = observer }
        return AnyCancellable { [weak self] in
            self?.syncObservers.withLock { _ = $0.liveState.removeValue(forKey: id) }
        }
    }

    /// Synchronously observe immediate writer invalidations from any actor during the mutation itself.
    nonisolated func addWriterInvalidationObserver(_ observer: @escaping @Sendable (UUID) -> Void) -> AnyCancellable {
        let id = UUID()
        syncObservers.withLock { $0.invalidations[id] = observer }
        return AnyCancellable { [weak self] in
            self?.syncObservers.withLock { _ = $0.invalidations.removeValue(forKey: id) }
        }
    }

    /// Observe writer live-state changes as an `AsyncStream` across actors.
    func observeWriterLiveStateChanges() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        writerChanges.liveStateContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.removeWriterLiveStateObserver(id)
            }
        }
        return stream
    }

    private func removeWriterLiveStateObserver(_ id: UUID) {
        writerChanges.liveStateContinuations.removeValue(forKey: id)
    }

    /// Sent during the change itself, so a reader may only withdraw what it cached about the writer.
    var writerInvalidations: AnyPublisher<UUID, Never> {
        writerChanges.immediate.eraseToAnyPublisher()
    }

    /// Observe coalesced writer run-state changes as an `AsyncStream` across actors.
    func observeWriterRunStateChanges() -> AsyncStream<Set<UUID>> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Set<UUID>>.makeStream(bufferingPolicy: .unbounded)
        writerChanges.changeContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.removeWriterRunStateObserver(id)
            }
        }
        return stream
    }

    private func removeWriterRunStateObserver(_ id: UUID) {
        writerChanges.changeContinuations.removeValue(forKey: id)
    }

    /// Deliver after synchronous replacement/rebinding has finished, including both sides of a conflict.
    func invalidateWriterRunState(sessionID: UUID) {
        withdrawStartupCatalog(sessionID: sessionID)
        publishCheckout(of: sessionID)
        writerChanges.immediate.send(sessionID)
        let immediateObservers = syncObservers.withLock { Array($0.invalidations.values) }
        for observer in immediateObservers {
            observer(sessionID)
        }
        let schedule = writerChanges.pending.isEmpty
        writerChanges.pending.insert(sessionID)
        guard schedule else { return }
        Task { [weak self] in
            guard let self else { return }
            let changed = writerChanges.pending
            writerChanges.pending = []
            writerChanges.subject.send(changed)
            for continuation in writerChanges.changeContinuations.values {
                continuation.yield(changed)
            }
        }
    }
}

/// Optional exact-object presentation attachment. This is not a writer registration or a run
/// lifecycle owner: detach only stops projections. Runtime activity is updated even when no
/// presenter exists, and a late detach token cannot disconnect a newer presenter.
@AgentSessionActor
package final class AgentSessionPresentationRuntime {
    package nonisolated init() {}

    // W4-REMOVE: Legacy `AgentTabSession`-callback `Sink` preserved (Option B) until W4 switches `W25-9B` & `Tests/` to `EventSink`.
    package struct Sink {
        package typealias SessionAction = @AgentSessionActor (AgentTabSession) -> Void
        package typealias SessionBoolAction = @AgentSessionActor (AgentTabSession, Bool) -> Void
        package typealias SessionRefreshAction = @AgentSessionActor (AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void
        package typealias SessionOptionalStringAction = @AgentSessionActor (AgentTabSession, String?) -> Void
        package typealias SessionAssistantDeltaAction = @AgentSessionActor (AgentTabSession, Int, UInt64) -> Void
        package typealias SessionUUIDAction = @AgentSessionActor (AgentTabSession, UUID) -> Void
        package typealias UUIDAction = @AgentSessionActor (UUID) -> Void
        package typealias SessionStringAction = @AgentSessionActor (AgentTabSession, String) -> Void
        package typealias SessionDraftRestoredAction = @AgentSessionActor (AgentTabSession, AgentComposerDraftRestorationEvent) -> Void
        package typealias SessionModelConfigAction = @AgentSessionActor (AgentTabSession, AgentModelCatalogSelection) -> Void
        package typealias SessionHydrationAction = @AgentSessionActor (AgentTabSession, AgentSessionHydrationProjection) -> Void
        package typealias SessionSaveCommittedAction = @AgentSessionActor (AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void
        package typealias Predicate = @AgentSessionActor () -> Bool
        package typealias SessionPredicate = @AgentSessionActor (AgentTabSession) -> Bool
        package typealias SessionDisplayNameProvider = @AgentSessionActor (AgentTabSession) -> String?

        package let activityChanged: SessionBoolAction
        package let refresh: SessionRefreshAction
        package let turnComplete: SessionAction
        package let turnFailed: SessionOptionalStringAction
        package var assistantDelta: SessionAssistantDeltaAction?
        package var derivedTranscript: SessionAction?
        package var prepareTerminal: SessionAction?
        package var composerClaim: SessionAction?
        package var composerStartWithdrawal: SessionUUIDAction?
        package var steerReady: SessionAction?
        package var binding: SessionAction?
        package var interaction: SessionAction?
        package var elapsedTime: SessionAction?
        package var runState: SessionAction?
        package var oversightBinding: SessionAction?
        package var oversightProjection: SessionAction?
        package var oversightPolicy: SessionAction?
        package var permissions: SessionAction?
        package var providerSwitchSummary: UUIDAction?
        package var worktreeOperations: SessionAction?
        package var draftChanged: SessionStringAction?
        package var draftRestored: SessionDraftRestoredAction?
        package var modelConfiguration: SessionModelConfigAction?
        package var reasoningEffort: SessionAction?
        package var mcpControl: SessionBoolAction?
        package var hydration: SessionHydrationAction?
        package var saveCommitted: SessionSaveCommittedAction?
        package var isAvailable: Predicate?
        package var admitsNewWork: Predicate?
        package var isActivelyPresenting: SessionPredicate?
        package var canPublishActiveTranscriptBindings: SessionPredicate?
        package var codexSelection: SessionAction?
        package var sessionDisplayName: SessionDisplayNameProvider?

        package init(
            activityChanged: @escaping SessionBoolAction,
            refresh: @escaping SessionRefreshAction,
            turnComplete: @escaping SessionAction,
            turnFailed: @escaping SessionOptionalStringAction,
            assistantDelta: SessionAssistantDeltaAction? = nil,
            derivedTranscript: SessionAction? = nil,
            prepareTerminal: SessionAction? = nil,
            composerClaim: SessionAction? = nil,
            composerStartWithdrawal: SessionUUIDAction? = nil,
            steerReady: SessionAction? = nil,
            binding: SessionAction? = nil,
            interaction: SessionAction? = nil,
            elapsedTime: SessionAction? = nil,
            runState: SessionAction? = nil,
            oversightBinding: SessionAction? = nil,
            oversightProjection: SessionAction? = nil,
            oversightPolicy: SessionAction? = nil,
            permissions: SessionAction? = nil,
            providerSwitchSummary: UUIDAction? = nil,
            worktreeOperations: SessionAction? = nil,
            draftChanged: SessionStringAction? = nil,
            draftRestored: SessionDraftRestoredAction? = nil,
            modelConfiguration: SessionModelConfigAction? = nil,
            reasoningEffort: SessionAction? = nil,
            mcpControl: SessionBoolAction? = nil,
            hydration: SessionHydrationAction? = nil,
            saveCommitted: SessionSaveCommittedAction? = nil,
            isAvailable: Predicate? = nil,
            admitsNewWork: Predicate? = nil,
            isActivelyPresenting: SessionPredicate? = nil,
            canPublishActiveTranscriptBindings: SessionPredicate? = nil,
            codexSelection: SessionAction? = nil,
            sessionDisplayName: SessionDisplayNameProvider? = nil
        ) {
            self.activityChanged = activityChanged
            self.refresh = refresh
            self.turnComplete = turnComplete
            self.turnFailed = turnFailed
            self.assistantDelta = assistantDelta
            self.derivedTranscript = derivedTranscript
            self.prepareTerminal = prepareTerminal
            self.composerClaim = composerClaim
            self.composerStartWithdrawal = composerStartWithdrawal
            self.steerReady = steerReady
            self.binding = binding
            self.interaction = interaction
            self.elapsedTime = elapsedTime
            self.runState = runState
            self.oversightBinding = oversightBinding
            self.oversightProjection = oversightProjection
            self.oversightPolicy = oversightPolicy
            self.permissions = permissions
            self.providerSwitchSummary = providerSwitchSummary
            self.worktreeOperations = worktreeOperations
            self.draftChanged = draftChanged
            self.draftRestored = draftRestored
            self.modelConfiguration = modelConfiguration
            self.reasoningEffort = reasoningEffort
            self.mcpControl = mcpControl
            self.hydration = hydration
            self.saveCommitted = saveCommitted
            self.isAvailable = isAvailable
            self.admitsNewWork = admitsNewWork
            self.isActivelyPresenting = isActivelyPresenting
            self.canPublishActiveTranscriptBindings = canPublishActiveTranscriptBindings
            self.codexSelection = codexSelection
            self.sessionDisplayName = sessionDisplayName
        }
    }

    // W4-REMOVE: Legacy `DetachedSink` preserved (Option B) until W4 switches callers to `DetachedEventSink`.
    /// App-only projection. This sink cannot mutate a view model or supply runtime commands.
    package struct DetachedSink {
        package typealias VoidAction = @AgentSessionActor () -> Void

        package let turnComplete: Sink.SessionAction
        package let turnFailed: Sink.SessionOptionalStringAction
        package let stateChanged: VoidAction

        package init(
            turnComplete: @escaping Sink.SessionAction,
            turnFailed: @escaping Sink.SessionOptionalStringAction,
            stateChanged: @escaping VoidAction
        ) {
            self.turnComplete = turnComplete
            self.turnFailed = turnFailed
            self.stateChanged = stateChanged
        }
    }

    /// Immutable value snapshot captured at presentation-event emission time so UI
    /// observers never receive a live `AgentTabSession` across actor boundaries.
    // swiftformat:disable:next redundantSendable
    package struct SessionEventSnapshot: Equatable, Sendable {
        package let tabID: UUID
        package let sessionID: UUID?
        package let workspaceID: UUID?
        package let runState: AgentSessionRunState
        package let runningStatusText: String?
        package let activeAgentRunStartedAt: Date?
        package let selectedAgentRaw: String
        package let selectedModelRaw: String
        package let selectedReasoningEffortRaw: String?
        package let isMCPControlled: Bool
        package let hasLoadedPersistedState: Bool
        package let bindingTransitionGeneration: UInt64
        package let sourceItemsRevision: Int
        package let terminalCommitInProgress: Bool

        package init(
            tabID: UUID,
            sessionID: UUID?,
            workspaceID: UUID?,
            runState: AgentSessionRunState,
            runningStatusText: String?,
            activeAgentRunStartedAt: Date?,
            selectedAgentRaw: String,
            selectedModelRaw: String,
            selectedReasoningEffortRaw: String?,
            isMCPControlled: Bool,
            hasLoadedPersistedState: Bool,
            bindingTransitionGeneration: UInt64,
            sourceItemsRevision: Int,
            terminalCommitInProgress: Bool
        ) {
            self.tabID = tabID
            self.sessionID = sessionID
            self.workspaceID = workspaceID
            self.runState = runState
            self.runningStatusText = runningStatusText
            self.activeAgentRunStartedAt = activeAgentRunStartedAt
            self.selectedAgentRaw = selectedAgentRaw
            self.selectedModelRaw = selectedModelRaw
            self.selectedReasoningEffortRaw = selectedReasoningEffortRaw
            self.isMCPControlled = isMCPControlled
            self.hasLoadedPersistedState = hasLoadedPersistedState
            self.bindingTransitionGeneration = bindingTransitionGeneration
            self.sourceItemsRevision = sourceItemsRevision
            self.terminalCommitInProgress = terminalCommitInProgress
        }
    }

    /// Value-only presentation events delivered asynchronously across the session-actor boundary.
    // swiftformat:disable:next redundantSendable
    package enum Event: Equatable, Sendable {
        case activityChanged(SessionEventSnapshot, isActive: Bool)
        case refresh(SessionEventSnapshot, urgent: Bool, scope: AgentSessionPresentationRefreshScope)
        case turnComplete(SessionEventSnapshot)
        case turnFailed(SessionEventSnapshot, errorText: String?)
        case assistantDelta(SessionEventSnapshot, sourceItemsRevision: Int, flushGeneration: UInt64)
        case derivedTranscript(SessionEventSnapshot)
        case prepareTerminal(SessionEventSnapshot)
        case composerClaim(SessionEventSnapshot)
        case composerStartWithdrawal(SessionEventSnapshot, attemptID: UUID)
        case steerReady(SessionEventSnapshot)
        case binding(SessionEventSnapshot)
        case interaction(SessionEventSnapshot)
        case elapsedTime(SessionEventSnapshot)
        case runState(SessionEventSnapshot)
        case oversightBinding(SessionEventSnapshot)
        case oversightProjection(SessionEventSnapshot)
        case oversightPolicy(SessionEventSnapshot)
        case permissions(SessionEventSnapshot)
        case providerSwitchSummary(tabID: UUID)
        case worktreeOperations(SessionEventSnapshot)
        case draftChanged(SessionEventSnapshot, previousText: String)
        case draftRestored(SessionEventSnapshot, eventID: UUID, tabID: UUID, text: String, message: String)
        case modelConfiguration(SessionEventSnapshot, agentKindRaw: String, modelRaw: String, reasoningEffortRaw: String?)
        case reasoningEffort(SessionEventSnapshot)
        case mcpControl(SessionEventSnapshot, controlled: Bool)
        case hydrationSortDate(SessionEventSnapshot, Date?)
        case hydrationRestored(SessionEventSnapshot, sessionID: UUID, tabID: UUID)
        case saveCommitted(SessionEventSnapshot, savedSessionID: UUID, acknowledgedCreation: Bool, canonicalItemCount: Int)
        case codexSelection(SessionEventSnapshot)
        case detachedStateChanged
    }

    /// Actor-safe value sink for presenters observing session events without holding `AgentTabSession`.
    // swiftformat:disable:next redundantSendable
    package struct EventSink: Sendable {
        package typealias DeliverAction = @Sendable (Event) -> Void
        package typealias Predicate = @Sendable () -> Bool
        package typealias TabPredicate = @Sendable (UUID) -> Bool
        package typealias TabDisplayNameProvider = @Sendable (UUID) -> String?

        package let deliver: DeliverAction
        package var isAvailable: Predicate?
        package var admitsNewWork: Predicate?
        package var isActivelyPresentingTab: TabPredicate?
        package var canPublishActiveTranscriptBindingsForTab: TabPredicate?
        package var sessionDisplayNameForTab: TabDisplayNameProvider?

        package init(
            deliver: @escaping DeliverAction,
            isAvailable: Predicate? = nil,
            admitsNewWork: Predicate? = nil,
            isActivelyPresentingTab: TabPredicate? = nil,
            canPublishActiveTranscriptBindingsForTab: TabPredicate? = nil,
            sessionDisplayNameForTab: TabDisplayNameProvider? = nil
        ) {
            self.deliver = deliver
            self.isAvailable = isAvailable
            self.admitsNewWork = admitsNewWork
            self.isActivelyPresentingTab = isActivelyPresentingTab
            self.canPublishActiveTranscriptBindingsForTab = canPublishActiveTranscriptBindingsForTab
            self.sessionDisplayNameForTab = sessionDisplayNameForTab
        }
    }

    /// App-only value sink for detached run notifications without passing `AgentTabSession`.
    // swiftformat:disable:next redundantSendable
    package struct DetachedEventSink: Sendable {
        package let deliver: EventSink.DeliverAction

        package init(deliver: @escaping EventSink.DeliverAction) {
            self.deliver = deliver
        }
    }

    package static func eventSnapshot(for session: AgentTabSession) -> SessionEventSnapshot {
        SessionEventSnapshot(
            tabID: session.tabID,
            sessionID: session.activeAgentSessionID,
            workspaceID: session.persistentSessionBindingIdentity?.workspaceID,
            runState: session.runState,
            runningStatusText: session.runningStatusText,
            activeAgentRunStartedAt: session.activeAgentRunStartedAt,
            selectedAgentRaw: session.selectedAgent.rawValue,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            isMCPControlled: session.mcpControlContext != nil,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: session.sourceItemsRevision,
            terminalCommitInProgress: session.terminalCommitInProgress
        )
    }

    package var detachedSink: DetachedSink?
    package var detachedEventSink: DetachedEventSink?
    package var onTranscriptObserverAttached: Sink.SessionAction?
    private let transcriptChanges = PassthroughSubject<ObjectIdentifier?, Never>()
    private let transcriptObserverCounts = OSAllocatedUnfairLock<[ObjectIdentifier: Int]>(initialState: [:])
    private var transcriptChangeContinuations: [UUID: (identity: ObjectIdentifier, continuation: AsyncStream<Void>.Continuation)] = [:]
    private var eventStreamObservers: [UUID: (identity: ObjectIdentifier?, continuation: AsyncStream<Event>.Continuation)] = [:]

    package func hasTranscriptObserver(for session: AgentTabSession) -> Bool {
        let identity = ObjectIdentifier(session)
        return transcriptObserverCounts.withLock { ($0[identity] ?? 0) > 0 }
    }

    /// A transcript reader observes values without becoming an interactive presenter.
    package func transcriptChanges(for session: AgentTabSession) -> AnyPublisher<Void, Never> {
        let identity = ObjectIdentifier(session)
        let counts = transcriptObserverCounts
        let subject = transcriptChanges
        return Deferred { [weak self, weak session] in
            let active = OSAllocatedUnfairLock<Bool>(initialState: false)
            let release: @Sendable () -> Void = {
                let shouldDecrement = active.withLock { isActive -> Bool in
                    guard isActive else { return false }
                    isActive = false
                    return true
                }
                guard shouldDecrement else { return }
                counts.withLock {
                    let next = ($0[identity] ?? 1) - 1
                    if next > 0 { $0[identity] = next } else { $0.removeValue(forKey: identity) }
                }
            }
            return subject
                .filter { $0 == nil || $0 == identity }
                .map { _ in () }
                .handleEvents(
                    receiveSubscription: { _ in
                        let shouldIncrement = active.withLock { isActive -> Bool in
                            guard !isActive else { return false }
                            isActive = true
                            return true
                        }
                        guard shouldIncrement else { return }
                        counts.withLock { $0[identity, default: 0] += 1 }
                        Task { [weak self, weak session] in
                            guard let self, let session else { return }
                            await notifyTranscriptObserverAttached(session)
                        }
                    },
                    receiveCompletion: { _ in release() },
                    receiveCancel: { release() }
                )
        }
        .eraseToAnyPublisher()
    }

    /// Actor-safe stream equivalent of `transcriptChanges(for:)` for cross-actor readers.
    package func observeTranscriptChanges(for session: AgentTabSession) -> AsyncStream<Void> {
        let identity = ObjectIdentifier(session)
        let observerID = UUID()
        let counts = transcriptObserverCounts
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        counts.withLock { $0[identity, default: 0] += 1 }
        transcriptChangeContinuations[observerID] = (identity, continuation)
        Task { [weak self, weak session] in
            guard let self, let session else { return }
            await notifyTranscriptObserverAttached(session)
        }
        continuation.onTermination = { [weak self] _ in
            counts.withLock {
                let next = ($0[identity] ?? 1) - 1
                if next > 0 { $0[identity] = next } else { $0.removeValue(forKey: identity) }
            }
            Task { [weak self] in
                await self?.removeTranscriptChangeContinuation(observerID)
            }
        }
        return stream
    }

    private func removeTranscriptChangeContinuation(_ id: UUID) {
        transcriptChangeContinuations.removeValue(forKey: id)
    }

    /// Observe pure `Sendable` presentation events for one session (or all sessions when `nil`).
    package func observeEvents(for session: AgentTabSession? = nil) -> AsyncStream<Event> {
        let observerID = UUID()
        let identity = session.map(ObjectIdentifier.init)
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        eventStreamObservers[observerID] = (identity, continuation)
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.removeEventStreamObserver(observerID)
            }
        }
        return stream
    }

    private func removeEventStreamObserver(_ id: UUID) {
        eventStreamObservers.removeValue(forKey: id)
    }

    private func notifyTranscriptObserverAttached(_ session: AgentTabSession) {
        onTranscriptObserverAttached?(session)
    }

    package func transcriptSnapshotChanged(_ session: AgentTabSession) {
        let identity = ObjectIdentifier(session)
        transcriptChanges.send(identity)
        for entry in transcriptChangeContinuations.values where entry.identity == identity {
            entry.continuation.yield(())
        }
    }

    package func notifyTranscriptReaders() {
        transcriptChanges.send(nil)
        for entry in transcriptChangeContinuations.values {
            entry.continuation.yield(())
        }
    }

    package func hasPresenter(for session: AgentTabSession) -> Bool {
        sink(for: session) != nil || eventSink(for: session) != nil
    }

    package func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        if let legacy = sink(for: session), let result = legacy.isActivelyPresenting?(session) {
            return result
        }
        return eventSink(for: session)?.isActivelyPresentingTab?(session.tabID) == true
    }

    package func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool {
        if let legacy = sink(for: session), let result = legacy.canPublishActiveTranscriptBindings?(session) {
            return result
        }
        return eventSink(for: session)?.canPublishActiveTranscriptBindingsForTab?(session.tabID) ?? true
    }

    package func codexSelectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.codexSelection?(session)
        emitEvent(.codexSelection(Self.eventSnapshot(for: session)), for: session)
    }

    package func sessionDisplayName(for session: AgentTabSession) -> String? {
        if let legacy = sink(for: session), let name = legacy.sessionDisplayName?(session) {
            return name
        }
        return eventSink(for: session)?.sessionDisplayNameForTab?(session.tabID)
    }

    package func refreshDetachedState() {
        detachedSink?.stateChanged()
        detachedEventSink?.deliver(.detachedStateChanged)
        broadcastEvent(.detachedStateChanged, sessionIdentity: nil)
        notifyTranscriptReaders()
    }

    package struct Attachment: Equatable, Sendable {
        fileprivate let sessionIdentity: ObjectIdentifier
        fileprivate let generation: UUID
    }

    private struct Entry {
        package weak var session: AgentTabSession?
        package let attachment: Attachment
        package let sink: Sink
    }

    private struct EventEntry {
        weak var session: AgentTabSession?
        let attachment: Attachment
        let sink: EventSink
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var eventEntries: [ObjectIdentifier: EventEntry] = [:]
    private nonisolated static let mainActorUISyncSuppressionDepth = OSAllocatedUnfairLock(initialState: 0)
    private nonisolated let activeUISyncSuppressionDepth = OSAllocatedUnfairLock<Int>(initialState: 0)
    /// The bridge's display state for this host. A presenter can attach at any time
    /// and read the same generation-qualified rows.
    package var monitorProjectionStorage: [DomainAgentSessionLinkEndpointIdentity: Any] = [:]

    package func oversightProjectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightProjection?(session)
        emitEvent(.oversightProjection(Self.eventSnapshot(for: session)), for: session)
    }

    package func oversightPolicyChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightPolicy?(session)
        emitEvent(.oversightPolicy(Self.eventSnapshot(for: session)), for: session)
    }

    package nonisolated static var isMainActorUISyncSuppressed: Bool {
        mainActorUISyncSuppressionDepth.withLock { $0 > 0 }
    }

    @discardableResult
    package nonisolated static func withMainActorUISyncSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        mainActorUISyncSuppressionDepth.withLock { $0 += 1 }
        defer { mainActorUISyncSuppressionDepth.withLock { $0 -= 1 } }
        return try body()
    }

    package nonisolated var isActiveUISyncSuppressed: Bool {
        activeUISyncSuppressionDepth.withLock { $0 > 0 } || Self.isMainActorUISyncSuppressed
    }

    @discardableResult
    package nonisolated func withActiveUISyncSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        activeUISyncSuppressionDepth.withLock { $0 += 1 }
        defer { activeUISyncSuppressionDepth.withLock { $0 -= 1 } }
        return try body()
    }

    package func composerStartWithdrawn(_ session: AgentTabSession, attemptID: UUID) {
        sink(for: session)?.composerStartWithdrawal?(session, attemptID)
        emitEvent(.composerStartWithdrawal(Self.eventSnapshot(for: session), attemptID: attemptID), for: session)
    }

    package func steerWhenReady(_ session: AgentTabSession) {
        sink(for: session)?.steerReady?(session)
        emitEvent(.steerReady(Self.eventSnapshot(for: session)), for: session)
    }

    package func composerClaimChanged(_ session: AgentTabSession) {
        sink(for: session)?.composerClaim?(session)
        emitEvent(.composerClaim(Self.eventSnapshot(for: session)), for: session)
        requestUIRefresh(for: session, urgent: true)
    }

    package func prepareTerminalPublication(_ session: AgentTabSession) {
        sink(for: session)?.prepareTerminal?(session)
        emitEvent(.prepareTerminal(Self.eventSnapshot(for: session)), for: session)
    }

    package func attach(_ session: AgentTabSession, sink: Sink) -> Attachment {
        entries = entries.filter { $0.value.session != nil }
        let attachment = Attachment(sessionIdentity: ObjectIdentifier(session), generation: UUID())
        entries[attachment.sessionIdentity] = Entry(session: session, attachment: attachment, sink: sink)
        eventEntries.removeValue(forKey: attachment.sessionIdentity)
        refreshDetachedState()
        return attachment
    }

    package func attach(_ session: AgentTabSession, eventSink: EventSink) -> Attachment {
        eventEntries = eventEntries.filter { $0.value.session != nil }
        let attachment = Attachment(sessionIdentity: ObjectIdentifier(session), generation: UUID())
        eventEntries[attachment.sessionIdentity] = EventEntry(session: session, attachment: attachment, sink: eventSink)
        entries.removeValue(forKey: attachment.sessionIdentity)
        refreshDetachedState()
        return attachment
    }

    /// Seed only the exact attachment that survives both authority checks, delivering an
    /// immutable snapshot to the caller instead of handing out a live `AgentTabSession`.
    package func attachCurrent(
        _ session: AgentTabSession,
        eventSink: EventSink,
        isDestinationCurrent: @escaping EventSink.Predicate,
        seed: (@Sendable (SessionEventSnapshot) -> Void)? = nil
    ) -> Attachment? {
        guard isDestinationCurrent(), eventSink.isAvailable?() != false else { return nil }
        var qualifiedSink = eventSink
        qualifiedSink.isAvailable = { isDestinationCurrent() && eventSink.isAvailable?() != false }
        let identity = ObjectIdentifier(session)
        let incumbent = eventEntries[identity]
        let attachment = attach(session, eventSink: qualifiedSink)
        func candidateIsCurrent() -> Bool {
            qualifiedSink.isAvailable?() == true && eventEntries[identity]?.attachment == attachment
        }
        func rollBackCandidate() {
            let validIncumbent = incumbent?.session === session && incumbent?.sink.isAvailable?() != false
            guard eventEntries[identity]?.attachment == attachment else { return }
            eventEntries[identity] = validIncumbent ? incumbent : nil
            refreshDetachedState()
        }
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        seed?(Self.eventSnapshot(for: session))
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        return attachment
    }

    /// Seed only the exact attachment that survives both authority checks. Projection hooks can
    /// synchronously replace the destination; an obsolete candidate must not remove its successor.
    package func attachCurrent(
        _ session: AgentTabSession,
        sink: Sink,
        isDestinationCurrent: @escaping Sink.Predicate,
        seed: Sink.SessionAction
    ) -> Attachment? {
        guard isDestinationCurrent(), sink.isAvailable?() != false else { return nil }
        var qualifiedSink = sink
        qualifiedSink.isAvailable = { isDestinationCurrent() && sink.isAvailable?() != false }
        let identity = ObjectIdentifier(session)
        let incumbent = entries[identity]
        let attachment = attach(session, sink: qualifiedSink)
        func candidateIsCurrent() -> Bool {
            qualifiedSink.isAvailable?() == true && entries[identity]?.attachment == attachment
        }
        func rollBackCandidate() {
            let validIncumbent = incumbent?.session === session && incumbent?.sink.isAvailable?() != false
            guard entries[identity]?.attachment == attachment else { return }
            entries[identity] = validIncumbent ? incumbent : nil
            refreshDetachedState()
        }
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        seed(session)
        guard candidateIsCurrent() else {
            rollBackCandidate()
            return nil
        }
        return attachment
    }

    package func detach(_ attachment: Attachment) {
        var didDetach = false
        if entries[attachment.sessionIdentity]?.attachment == attachment {
            entries.removeValue(forKey: attachment.sessionIdentity)
            didDetach = true
        }
        if eventEntries[attachment.sessionIdentity]?.attachment == attachment {
            eventEntries.removeValue(forKey: attachment.sessionIdentity)
            didDetach = true
        }
        guard didDetach else { return }
        refreshDetachedState()
    }

    package func currentAttachment(for session: AgentTabSession) -> Attachment? {
        qualifiedEntry(for: session)?.attachment ?? qualifiedEventEntry(for: session)?.attachment
    }

    /// A closing presenter can still receive terminal projection without admitting work.
    package func admissionAttachment(for session: AgentTabSession) -> Attachment? {
        let identity = ObjectIdentifier(session)
        if let entry = qualifiedEntry(for: session), entry.sink.admitsNewWork?() != false,
           entries[identity]?.attachment == entry.attachment
        {
            return entry.attachment
        }
        if let entry = qualifiedEventEntry(for: session), entry.sink.admitsNewWork?() != false,
           eventEntries[identity]?.attachment == entry.attachment
        {
            return entry.attachment
        }
        return nil
    }

    private func qualifiedEntry(for session: AgentTabSession) -> Entry? {
        let identity = ObjectIdentifier(session)
        guard let entry = entries[identity], entry.session === session,
              entry.sink.isAvailable?() != false,
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry
    }

    private func qualifiedEventEntry(for session: AgentTabSession) -> EventEntry? {
        let identity = ObjectIdentifier(session)
        guard let entry = eventEntries[identity], entry.session === session,
              entry.sink.isAvailable?() != false,
              eventEntries[identity]?.attachment == entry.attachment else { return nil }
        return entry
    }

    private func sink(for session: AgentTabSession) -> Sink? {
        qualifiedEntry(for: session)?.sink
    }

    private func eventSink(for session: AgentTabSession) -> EventSink? {
        qualifiedEventEntry(for: session)?.sink
    }

    private func emitEvent(_ event: Event, for session: AgentTabSession) {
        eventSink(for: session)?.deliver(event)
        broadcastEvent(event, sessionIdentity: ObjectIdentifier(session))
    }

    private func broadcastEvent(_ event: Event, sessionIdentity: ObjectIdentifier?) {
        for observer in eventStreamObservers.values {
            if observer.identity == nil || sessionIdentity == nil || observer.identity == sessionIdentity {
                observer.continuation.yield(event)
            }
        }
    }

    package func assistantDeltaApplied(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
        sink(for: session)?.assistantDelta?(session, sourceItemsRevision, flushGeneration)
        emitEvent(
            .assistantDelta(
                Self.eventSnapshot(for: session),
                sourceItemsRevision: sourceItemsRevision,
                flushGeneration: flushGeneration
            ),
            for: session
        )
        transcriptSnapshotChanged(session)
    }

    package func mcpControlChanged(_ session: AgentTabSession, controlled: Bool) {
        let legacySink = sink(for: session)
        let valueSink = eventSink(for: session)
        if legacySink != nil || valueSink != nil {
            legacySink?.mcpControl?(session, controlled)
            emitEvent(.mcpControl(Self.eventSnapshot(for: session), controlled: controlled), for: session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func hydrationProjected(_ session: AgentTabSession, event: AgentSessionHydrationProjection) {
        sink(for: session)?.hydration?(session, event)
        let snapshot = Self.eventSnapshot(for: session)
        switch event {
        case let .sortDate(date):
            emitEvent(.hydrationSortDate(snapshot, date), for: session)
        case let .restored(entry):
            emitEvent(.hydrationRestored(snapshot, sessionID: entry.id, tabID: entry.tabID), for: session)
        }
        transcriptSnapshotChanged(session)
    }

    package func sessionSaveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        sink(for: session)?.saveCommitted?(session, receipt, canonicalItemCount)
        emitEvent(
            .saveCommitted(
                Self.eventSnapshot(for: session),
                savedSessionID: receipt.payload.id,
                acknowledgedCreation: receipt.acknowledgedCreation,
                canonicalItemCount: canonicalItemCount
            ),
            for: session
        )
        transcriptSnapshotChanged(session)
    }

    package func permissionsChanged(_ session: AgentTabSession) {
        sink(for: session)?.permissions?(session)
        emitEvent(.permissions(Self.eventSnapshot(for: session)), for: session)
        transcriptSnapshotChanged(session)
    }

    package func worktreeOperationsChanged(_ session: AgentTabSession) {
        sink(for: session)?.worktreeOperations?(session)
        emitEvent(.worktreeOperations(Self.eventSnapshot(for: session)), for: session)
        transcriptSnapshotChanged(session)
    }

    package func draftChanged(_ session: AgentTabSession, previousText: String) {
        sink(for: session)?.draftChanged?(session, previousText)
        emitEvent(.draftChanged(Self.eventSnapshot(for: session), previousText: previousText), for: session)
    }

    package func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent) {
        sink(for: session)?.draftRestored?(session, event)
        emitEvent(
            .draftRestored(
                Self.eventSnapshot(for: session),
                eventID: event.id,
                tabID: event.tabID,
                text: event.text,
                message: event.message
            ),
            for: session
        )
    }

    package func modelConfigurationChanged(_ session: AgentTabSession, selection: AgentModelCatalogSelection) {
        sink(for: session)?.modelConfiguration?(session, selection)
        emitEvent(
            .modelConfiguration(
                Self.eventSnapshot(for: session),
                agentKindRaw: selection.agent.rawValue,
                modelRaw: selection.option.rawValue,
                reasoningEffortRaw: selection.reasoningEffortRaw
            ),
            for: session
        )
        transcriptSnapshotChanged(session)
    }

    package func reasoningEffortChanged(_ session: AgentTabSession) {
        sink(for: session)?.reasoningEffort?(session)
        emitEvent(.reasoningEffort(Self.eventSnapshot(for: session)), for: session)
        transcriptSnapshotChanged(session)
    }

    package func oversightBindingChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightBinding?(session)
        emitEvent(.oversightBinding(Self.eventSnapshot(for: session)), for: session)
    }

    package func runStateChanged(_ session: AgentTabSession) {
        let legacySink = sink(for: session)
        let valueSink = eventSink(for: session)
        if legacySink != nil || valueSink != nil {
            legacySink?.runState?(session)
            emitEvent(.runState(Self.eventSnapshot(for: session)), for: session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func elapsedTimeChanged(_ session: AgentTabSession) {
        sink(for: session)?.elapsedTime?(session)
        emitEvent(.elapsedTime(Self.eventSnapshot(for: session)), for: session)
    }

    package func providerSwitchSummaryChanged(_ session: AgentTabSession) {
        sink(for: session)?.providerSwitchSummary?(session.tabID)
        emitEvent(.providerSwitchSummary(tabID: session.tabID), for: session)
    }

    package func bindingChanged(_ session: AgentTabSession) {
        let legacySink = sink(for: session)
        let valueSink = eventSink(for: session)
        if legacySink != nil || valueSink != nil {
            legacySink?.binding?(session)
            emitEvent(.binding(Self.eventSnapshot(for: session)), for: session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func interactionChanged(_ session: AgentTabSession) {
        let legacySink = sink(for: session)
        let valueSink = eventSink(for: session)
        if legacySink != nil || valueSink != nil {
            legacySink?.interaction?(session)
            emitEvent(.interaction(Self.eventSnapshot(for: session)), for: session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func derivedTranscriptChanged(_ session: AgentTabSession) {
        sink(for: session)?.derivedTranscript?(session)
        emitEvent(.derivedTranscript(Self.eventSnapshot(for: session)), for: session)
        transcriptSnapshotChanged(session)
    }

    package static func applyRunActivity(to session: AgentTabSession, isActive: Bool) {
        if isActive {
            if session.activeAgentRunStartedAt == nil { session.activeAgentRunStartedAt = Date() }
        } else {
            session.activeAgentRunStartedAt = nil
            session.deferredActiveAgentRunTimerRollback = nil
        }
    }

    package func setAgentRunActive(_ session: AgentTabSession, isActive: Bool) {
        Self.applyRunActivity(to: session, isActive: isActive)
        sink(for: session)?.activityChanged(session, isActive)
        emitEvent(.activityChanged(Self.eventSnapshot(for: session), isActive: isActive), for: session)
    }

    package func requestUIRefresh(for session: AgentTabSession, urgent: Bool = false, scope: AgentSessionPresentationRefreshScope = .full) {
        sink(for: session)?.refresh(session, urgent, scope)
        emitEvent(.refresh(Self.eventSnapshot(for: session), urgent: urgent, scope: scope), for: session)
        transcriptSnapshotChanged(session)
    }

    package func makeRunHooks() -> AgentRunPresentationHooks {
        .init(
            setAgentRunActive: { [self] session, isActive in
                setAgentRunActive(session, isActive: isActive)
            },
            requestUIRefresh: { [self] session, urgent in requestUIRefresh(for: session, urgent: urgent) },
            notifyAgentTurnComplete: { [self] session in
                let event = Event.turnComplete(Self.eventSnapshot(for: session))
                if let sink = sink(for: session) {
                    sink.turnComplete(session)
                } else if let valueSink = eventSink(for: session) {
                    valueSink.deliver(event)
                } else {
                    detachedSink?.turnComplete(session)
                    detachedEventSink?.deliver(event)
                }
                broadcastEvent(event, sessionIdentity: ObjectIdentifier(session))
            },
            notifyAgentTurnFailed: { [self] session, error in
                let event = Event.turnFailed(Self.eventSnapshot(for: session), errorText: error)
                if let sink = sink(for: session) {
                    sink.turnFailed(session, error)
                } else if let valueSink = eventSink(for: session) {
                    valueSink.deliver(event)
                } else {
                    detachedSink?.turnFailed(session, error)
                    detachedEventSink?.deliver(event)
                }
                broadcastEvent(event, sessionIdentity: ObjectIdentifier(session))
            }
        )
    }
}

package extension AgentSessionRuntimeStore {
    internal typealias IndexCommits = PassthroughSubject<(WriterIdentity, AgentSessionIndexEntry), Never>

    internal func publishIndexCommit(_ receipt: AgentSessionSaveRuntime.Receipt, writer: Writer, count: Int) {
        let payload = receipt.payload
        guard let parent = payload.parentSessionID, parent == writer.session.parentSessionID,
              receipt.writerIdentity == writer.identity, receipt.binding == writer.restoration,
              payload.id == writer.identity.sessionID, payload.workspaceID == writer.identity.workspaceID,
              payload.composeTabID == writer.binding.tabID,
              indexedRetainedChild(workspaceID: writer.identity.workspaceID, sessionID: payload.id)?.identity == writer.identity else { return }
        indexCommits.send((writer.identity, AgentSessionRestoreSupport.buildSidebarIndexEntry(
            from: payload, tabID: writer.binding.tabID, name: payload.name, itemCount: count
        )))
    }

    func observeIndexCommits(_ receive: @escaping @AgentSessionActor (WriterIdentity, AgentSessionIndexEntry) -> Void) -> AnyCancellable {
        indexCommits.sink { [weak self] identity, entry in
            // A previous subscriber can synchronously replace the binding.
            guard self?.indexedRetainedChild(workspaceID: identity.workspaceID, sessionID: entry.id)?.identity == identity else { return }
            receive(identity, entry)
        }
    }

    /// Observe peer index commits as an `AsyncStream` across actors without Combine callbacks.
    func observeIndexCommitsStream() -> AsyncStream<(WriterIdentity, AgentSessionIndexEntry)> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<(WriterIdentity, AgentSessionIndexEntry)>.makeStream(bufferingPolicy: .unbounded)
        writerChanges.indexCommitTokens[id] = indexCommits.sink { [weak self] identity, entry in
            guard self?.indexedRetainedChild(workspaceID: identity.workspaceID, sessionID: entry.id)?.identity == identity else { return }
            continuation.yield((identity, entry))
        }
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in
                await self?.removeIndexCommitStreamObserver(id)
            }
        }
        return stream
    }

    private func removeIndexCommitStreamObserver(_ id: UUID) {
        writerChanges.indexCommitTokens.removeValue(forKey: id)
    }
}
