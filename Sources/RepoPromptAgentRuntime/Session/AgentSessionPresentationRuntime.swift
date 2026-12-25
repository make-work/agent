import Combine
import Foundation
import os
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
    /// Store-wide invalidation for readers that have no presentation attachment to the writer.
    internal struct WriterChanges {
        fileprivate let subject = PassthroughSubject<Set<UUID>, Never>()
        fileprivate let immediate = PassthroughSubject<UUID, Never>()
        fileprivate let liveState = PassthroughSubject<Void, Never>()
        fileprivate var pending: Set<UUID> = []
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
    }

    /// Sent during the change itself, so a reader may only withdraw what it cached about the writer.
    var writerInvalidations: AnyPublisher<UUID, Never> {
        writerChanges.immediate.eraseToAnyPublisher()
    }

    /// Deliver after synchronous replacement/rebinding has finished, including both sides of a conflict.
    func invalidateWriterRunState(sessionID: UUID) {
        withdrawStartupCatalog(sessionID: sessionID)
        publishCheckout(of: sessionID)
        writerChanges.immediate.send(sessionID)
        let schedule = writerChanges.pending.isEmpty
        writerChanges.pending.insert(sessionID)
        guard schedule else { return }
        Task { [weak self] in
            guard let self else { return }
            let changed = writerChanges.pending
            writerChanges.pending = []
            writerChanges.subject.send(changed)
        }
    }
}

/// Optional exact-object presentation attachment. This is not a writer registration or a run
/// lifecycle owner: detach only stops projections. Runtime activity is updated even when no
/// presenter exists, and a late detach token cannot disconnect a newer presenter.
@MainActor
package final class AgentSessionPresentationRuntime {
    package init() {}

    package struct Sink {
        package typealias SessionAction = @MainActor (AgentTabSession) -> Void
        package typealias SessionBoolAction = @MainActor (AgentTabSession, Bool) -> Void
        package typealias SessionRefreshAction = @MainActor (AgentTabSession, Bool, AgentSessionPresentationRefreshScope) -> Void
        package typealias SessionOptionalStringAction = @MainActor (AgentTabSession, String?) -> Void
        package typealias SessionAssistantDeltaAction = @MainActor (AgentTabSession, Int, UInt64) -> Void
        package typealias SessionUUIDAction = @MainActor (AgentTabSession, UUID) -> Void
        package typealias UUIDAction = @MainActor (UUID) -> Void
        package typealias SessionStringAction = @MainActor (AgentTabSession, String) -> Void
        package typealias SessionDraftRestoredAction = @MainActor (AgentTabSession, AgentComposerDraftRestorationEvent) -> Void
        package typealias SessionModelConfigAction = @MainActor (AgentTabSession, AgentModelCatalogSelection) -> Void
        package typealias SessionHydrationAction = @MainActor (AgentTabSession, AgentSessionHydrationProjection) -> Void
        package typealias SessionSaveCommittedAction = @MainActor (AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void
        package typealias Predicate = @MainActor () -> Bool
        package typealias SessionPredicate = @MainActor (AgentTabSession) -> Bool
        package typealias SessionDisplayNameProvider = @MainActor (AgentTabSession) -> String?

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

    /// App-only projection. This sink cannot mutate a view model or supply runtime commands.
    package struct DetachedSink {
        package typealias VoidAction = @MainActor () -> Void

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

    package var detachedSink: DetachedSink?
    package var onTranscriptObserverAttached: Sink.SessionAction?
    private let transcriptChanges = PassthroughSubject<ObjectIdentifier?, Never>()
    private let transcriptObserverCounts = OSAllocatedUnfairLock<[ObjectIdentifier: Int]>(initialState: [:])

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

    private func notifyTranscriptObserverAttached(_ session: AgentTabSession) {
        onTranscriptObserverAttached?(session)
    }

    package func transcriptSnapshotChanged(_ session: AgentTabSession) {
        transcriptChanges.send(ObjectIdentifier(session))
    }

    package func notifyTranscriptReaders() {
        transcriptChanges.send(nil)
    }

    package func hasPresenter(for session: AgentTabSession) -> Bool {
        sink(for: session) != nil
    }

    package func isActivelyPresenting(_ session: AgentTabSession) -> Bool {
        sink(for: session)?.isActivelyPresenting?(session) == true
    }

    package func canPublishActiveTranscriptBindings(for session: AgentTabSession) -> Bool {
        sink(for: session)?.canPublishActiveTranscriptBindings?(session) ?? true
    }

    package func codexSelectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.codexSelection?(session)
    }

    package func sessionDisplayName(for session: AgentTabSession) -> String? {
        sink(for: session)?.sessionDisplayName?(session)
    }

    package func refreshDetachedState() {
        detachedSink?.stateChanged()
        transcriptChanges.send(nil)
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

    private var entries: [ObjectIdentifier: Entry] = [:]
    private var activeUISyncSuppressionDepth = 0
    /// The bridge's display state for this host. A presenter can attach at any time
    /// and read the same generation-qualified rows.
    package var monitorProjectionStorage: [DomainAgentSessionLinkEndpointIdentity: Any] = [:]

    package func oversightProjectionChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightProjection?(session)
    }

    package func oversightPolicyChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightPolicy?(session)
    }

    package var isActiveUISyncSuppressed: Bool {
        activeUISyncSuppressionDepth > 0
    }

    @discardableResult
    package func withActiveUISyncSuppressed<T>(_ body: () throws -> T) rethrows -> T {
        activeUISyncSuppressionDepth += 1
        defer { activeUISyncSuppressionDepth -= 1 }
        return try body()
    }

    package func composerStartWithdrawn(_ session: AgentTabSession, attemptID: UUID) {
        sink(for: session)?.composerStartWithdrawal?(session, attemptID)
    }

    package func steerWhenReady(_ session: AgentTabSession) {
        sink(for: session)?.steerReady?(session)
    }

    package func composerClaimChanged(_ session: AgentTabSession) {
        sink(for: session)?.composerClaim?(session)
        requestUIRefresh(for: session, urgent: true)
    }

    package func prepareTerminalPublication(_ session: AgentTabSession) {
        sink(for: session)?.prepareTerminal?(session)
    }

    package func attach(_ session: AgentTabSession, sink: Sink) -> Attachment {
        entries = entries.filter { $0.value.session != nil }
        let attachment = Attachment(sessionIdentity: ObjectIdentifier(session), generation: UUID())
        entries[attachment.sessionIdentity] = Entry(session: session, attachment: attachment, sink: sink)
        refreshDetachedState()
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
        guard entries[attachment.sessionIdentity]?.attachment == attachment else { return }
        entries.removeValue(forKey: attachment.sessionIdentity)
        refreshDetachedState()
    }

    package func currentAttachment(for session: AgentTabSession) -> Attachment? {
        qualifiedEntry(for: session)?.attachment
    }

    /// A closing presenter can still receive terminal projection without admitting work.
    package func admissionAttachment(for session: AgentTabSession) -> Attachment? {
        let identity = ObjectIdentifier(session)
        guard let entry = qualifiedEntry(for: session), entry.sink.admitsNewWork?() != false,
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry.attachment
    }

    private func qualifiedEntry(for session: AgentTabSession) -> Entry? {
        let identity = ObjectIdentifier(session)
        guard let entry = entries[identity], entry.session === session,
              entry.sink.isAvailable?() != false,
              entries[identity]?.attachment == entry.attachment else { return nil }
        return entry
    }

    private func sink(for session: AgentTabSession) -> Sink? {
        qualifiedEntry(for: session)?.sink
    }

    package func assistantDeltaApplied(_ session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64) {
        sink(for: session)?.assistantDelta?(session, sourceItemsRevision, flushGeneration)
        transcriptSnapshotChanged(session)
    }

    package func mcpControlChanged(_ session: AgentTabSession, controlled: Bool) {
        if let sink = sink(for: session) {
            sink.mcpControl?(session, controlled)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func hydrationProjected(_ session: AgentTabSession, event: AgentSessionHydrationProjection) {
        sink(for: session)?.hydration?(session, event)
        transcriptSnapshotChanged(session)
    }

    package func sessionSaveCommitted(_ session: AgentTabSession, receipt: AgentSessionSaveRuntime.Receipt, canonicalItemCount: Int) {
        sink(for: session)?.saveCommitted?(session, receipt, canonicalItemCount)
        transcriptSnapshotChanged(session)
    }

    package func permissionsChanged(_ session: AgentTabSession) {
        sink(for: session)?.permissions?(session)
        transcriptSnapshotChanged(session)
    }

    package func worktreeOperationsChanged(_ session: AgentTabSession) {
        sink(for: session)?.worktreeOperations?(session)
        transcriptSnapshotChanged(session)
    }

    package func draftChanged(_ session: AgentTabSession, previousText: String) {
        sink(for: session)?.draftChanged?(session, previousText)
    }

    package func draftRestored(_ session: AgentTabSession, event: AgentComposerDraftRestorationEvent) {
        sink(for: session)?.draftRestored?(session, event)
    }

    package func modelConfigurationChanged(_ session: AgentTabSession, selection: AgentModelCatalogSelection) {
        sink(for: session)?.modelConfiguration?(session, selection)
        transcriptSnapshotChanged(session)
    }

    package func reasoningEffortChanged(_ session: AgentTabSession) {
        sink(for: session)?.reasoningEffort?(session)
        transcriptSnapshotChanged(session)
    }

    package func oversightBindingChanged(_ session: AgentTabSession) {
        sink(for: session)?.oversightBinding?(session)
    }

    package func runStateChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) {
            sink.runState?(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func elapsedTimeChanged(_ session: AgentTabSession) {
        sink(for: session)?.elapsedTime?(session)
    }

    package func providerSwitchSummaryChanged(_ session: AgentTabSession) {
        sink(for: session)?.providerSwitchSummary?(session.tabID)
    }

    package func bindingChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) {
            sink.binding?(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func interactionChanged(_ session: AgentTabSession) {
        if let sink = sink(for: session) {
            sink.interaction?(session)
            transcriptSnapshotChanged(session)
        } else {
            refreshDetachedState()
        }
    }

    package func derivedTranscriptChanged(_ session: AgentTabSession) {
        sink(for: session)?.derivedTranscript?(session)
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
    }

    package func requestUIRefresh(for session: AgentTabSession, urgent: Bool = false, scope: AgentSessionPresentationRefreshScope = .full) {
        sink(for: session)?.refresh(session, urgent, scope)
        transcriptSnapshotChanged(session)
    }

    package func makeRunHooks() -> AgentRunPresentationHooks {
        .init(
            setAgentRunActive: { [self] session, isActive in
                setAgentRunActive(session, isActive: isActive)
            },
            requestUIRefresh: { [self] session, urgent in requestUIRefresh(for: session, urgent: urgent) },
            notifyAgentTurnComplete: { [self] session in
                if let sink = sink(for: session) { sink.turnComplete(session) }
                else { detachedSink?.turnComplete(session) }
            },
            notifyAgentTurnFailed: { [self] session, error in
                if let sink = sink(for: session) { sink.turnFailed(session, error) }
                else { detachedSink?.turnFailed(session, error) }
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

    func observeIndexCommits(_ receive: @escaping @MainActor (WriterIdentity, AgentSessionIndexEntry) -> Void) -> AnyCancellable {
        indexCommits.sink { [weak self] identity, entry in
            // A previous subscriber can synchronously replace the binding.
            guard self?.indexedRetainedChild(workspaceID: identity.workspaceID, sessionID: entry.id)?.identity == identity else { return }
            receive(identity, entry)
        }
    }
}
