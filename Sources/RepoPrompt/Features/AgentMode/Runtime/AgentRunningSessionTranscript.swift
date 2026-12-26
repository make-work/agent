import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

struct AgentW25RunningTranscriptRefreshState: Equatable {
    enum Disposition: Equatable {
        case released
        case invalidated
        case updated(
            isDetached: Bool,
            isLoading: Bool,
            snapshot: AgentRunningSessionTranscript.Snapshot?,
            clearsSnapshot: Bool,
            notifyUpdated: Bool
        )
    }

    let disposition: Disposition
}

enum AgentW25RunningTranscriptSignal: Sendable {
    case changed
    case deleted
}

/// Lock-protected main-actor selection and draft-recovery gate passed from
/// `AgentWindowSessionProjection` into `AgentWindowSessionPeerInput`.
final class AgentW25MainSelectionGate: Sendable {
    private struct State: Sendable {
        var isCurrentOnMain: Bool
        var isClosedOrTerminating: Bool
    }

    private let state: OSAllocatedUnfairLock<State>
    private let isClosedProvider: (@Sendable () -> Bool)?
    private let onAccepted: @Sendable () -> Void
    private let onRestore: @Sendable (String) -> Bool

    init(
        isCurrentOnMain: Bool,
        isClosedOrTerminating: Bool,
        isClosedProvider: (@Sendable () -> Bool)? = nil,
        onAccepted: @escaping @Sendable () -> Void,
        onRestore: @escaping @Sendable (String) -> Bool
    ) {
        state = OSAllocatedUnfairLock(
            initialState: State(
                isCurrentOnMain: isCurrentOnMain,
                isClosedOrTerminating: isClosedOrTerminating
            )
        )
        self.isClosedProvider = isClosedProvider
        self.onAccepted = onAccepted
        self.onRestore = onRestore
    }

    func update(isCurrentOnMain: Bool? = nil, isClosedOrTerminating: Bool? = nil) {
        state.withLock { current in
            if let isCurrentOnMain { current.isCurrentOnMain = isCurrentOnMain }
            if let isClosedOrTerminating { current.isClosedOrTerminating = isClosedOrTerminating }
        }
    }

    var isCurrentOnMain: Bool {
        state.withLock(\.isCurrentOnMain)
    }

    var isClosedOrTerminating: Bool {
        state.withLock(\.isClosedOrTerminating) || (isClosedProvider?() == true)
    }

    func notifyAccepted() {
        onAccepted()
    }

    func notifyRestore(_ text: String) -> Bool {
        onRestore(text)
    }
}

/// A value-only view of the exact writer. The observation never acquires a presenter or writer claim.
@MainActor
final class AgentRunningSessionTranscript: ObservableObject, Identifiable {
    enum PendingInteraction: Equatable {
        case codexHookReview(AgentCodexHookReviewRequest, isStrictModeEnabled: Bool)
        case applyEditsReview(PendingApplyEditsReview)
        case worktreeMergeReview(PendingWorktreeMergeReview)
        case approval(AgentApprovalRequest, allowsRememberedDecision: Bool)
        case permissions(AgentPermissionsRequest)
        case mcpElicitation(AgentMCPElicitationRequest)
        case userInput(AgentRequestUserInputRequest, allowsRememberedDecision: Bool)
        case askUser(AgentAskUserPendingState)
    }

    struct Snapshot: Equatable {
        let archivedRows: [AgentChatItem]
        let workingRows: [AgentChatItem]
        let runState: AgentSessionRunState
        let runningStatusText: String?
        let selectedAgent: AgentProviderKind
        let providerDisplayName: String
        let modelDisplayName: String
        let effortDisplayName: String?
        let turn: AgentSharedTurnTarget
        let isStopping: Bool
        let isMCPControlled: Bool
        let canHandOffToLocalTab: Bool
        var pendingInteraction: PendingInteraction?
    }

    let id = UUID()
    let writerIdentity: AgentSessionRuntimeStore.WriterIdentity
    let title: String
    /// The window that shows this transcript. Without one, every change redraws at once.
    private let screenUpdates: AgentWindowScreenUpdates
    /// Declared here so that `@Published` doesn't redraw by itself; its own publishers stay immediate.
    nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()
    @Published private(set) var isLoading = false {
        willSet { screenUpdates.redraw(objectWillChange) }
    }

    @Published private(set) var isDetached = false {
        willSet { screenUpdates.redraw(objectWillChange) }
    }

    @Published private(set) var snapshot: Snapshot? {
        willSet { screenUpdates.redraw(objectWillChange) }
    }

    typealias SelectionCheck = @MainActor () -> Bool

    var onSnapshotUpdated: (@MainActor (Snapshot) -> Void)?
    var onWriterReleased: (@MainActor () -> Void)?
    private let requiresAuthority: Bool
    private let selectionIsCurrent: SelectionCheck?
    private var isInvalidated = false
    private var observation: AnyCancellable?
    private var initialRefreshTask: Task<Void, Never>?
    private var coalesceTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var shownObservation: AnyCancellable?
    private var carrier: AnyCancellable?

    init(
        writerIdentity: AgentSessionRuntimeStore.WriterIdentity,
        title: String,
        initialIsDetached: Bool = false,
        initialIsLoading: Bool = false,
        initialSnapshot: Snapshot? = nil,
        screenUpdates: AgentWindowScreenUpdates? = nil,
        carrierChanges: AnyPublisher<Void, Never>? = nil,
        selectionIsCurrent: SelectionCheck? = nil
    ) {
        self.writerIdentity = writerIdentity
        self.title = title
        self.screenUpdates = screenUpdates ?? AgentWindowScreenUpdates()
        requiresAuthority = selectionIsCurrent != nil
        self.selectionIsCurrent = selectionIsCurrent
        isDetached = initialIsDetached
        isLoading = initialIsLoading
        snapshot = initialSnapshot

        // Published workspaces emit before the keyed carrier index is updated.
        carrier = carrierChanges?.receive(on: DispatchQueue.main)
            .sink { [weak self] in
                if self?.selectionIsCurrent?() == false { self?.invalidate() }
            }
        shownObservation = self.screenUpdates.shown.sink { [weak self] in
            self?.scheduleImmediateRefresh()
        }

        let identity = writerIdentity
        let (initialDoneStream, initialDoneContinuation) = AsyncStream<Void>.makeStream()
        initialRefreshTask = Task {
            for await _ in initialDoneStream { break }
        }
        let driver = Task { [weak self] in
            // Subscribe before initial refresh so hydration/run-state signals emitted while the
            // first refresh is in flight are never missed.
            let signals = await AgentSessionRuntimeStore.w25ObserveRunningTranscriptSignals(identity: identity)
            await self?.refreshFromRuntime()
            initialDoneContinuation.yield(())
            initialDoneContinuation.finish()
            for await signal in signals {
                guard !Task.isCancelled, let self, !isInvalidated else { break }
                switch signal {
                case .deleted:
                    invalidate()
                    onWriterReleased?()
                    return
                case .changed:
                    scheduleCoalescedRefresh()
                }
            }
        }
        observation = AnyCancellable {
            initialDoneContinuation.finish()
            driver.cancel()
        }
    }

    func awaitInitialRefreshIfNeeded() async {
        await initialRefreshTask?.value
    }

    private func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        observation?.cancel()
        observation = nil
        coalesceTask?.cancel()
        coalesceTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        shownObservation?.cancel()
        shownObservation = nil
        carrier?.cancel()
        carrier = nil
        isLoading = false
        snapshot = nil
    }

    private func scheduleCoalescedRefresh() {
        guard !isInvalidated, coalesceTask == nil else { return }
        coalesceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !isInvalidated else { return }
            coalesceTask = nil
            await refreshFromRuntime()
        }
    }

    private func scheduleImmediateRefresh() {
        guard !isInvalidated else { return }
        coalesceTask?.cancel()
        coalesceTask = nil
        refreshTask?.cancel()
        let updates = screenUpdates
        updates.beginAsyncRefresh()
        refreshTask = Task { [weak self] in
            defer { updates.endAsyncRefresh() }
            guard !Task.isCancelled, let self, !isInvalidated else { return }
            await refreshFromRuntime()
        }
    }

    private func refreshFromRuntime() async {
        guard !Task.isCancelled, !isInvalidated else { return }
        if selectionIsCurrent?() == false {
            invalidate()
            onWriterReleased?()
            return
        }
        let state = await AgentSessionRuntimeStore.w25EvaluateRunningTranscript(
            identity: writerIdentity,
            requiresAuthority: requiresAuthority,
            isWindowHidden: screenUpdates.isWindowHidden,
            hasExistingSnapshot: snapshot != nil
        )
        guard !Task.isCancelled, !isInvalidated else { return }
        if selectionIsCurrent?() == false {
            invalidate()
            onWriterReleased?()
            return
        }
        switch state.disposition {
        case .released:
            invalidate()
            onWriterReleased?()
        case .invalidated:
            invalidate()
        case let .updated(detached, loading, nextSnapshot, clearsSnapshot, notifyUpdated):
            if isDetached != detached { isDetached = detached }
            if clearsSnapshot, snapshot != nil { snapshot = nil }
            if isLoading != loading { isLoading = loading }
            if var nextSnapshot {
                if case let .askUser(pending)? = nextSnapshot.pendingInteraction {
                    nextSnapshot.pendingInteraction = .askUser(answerEdits.applied(to: pending))
                }
                if snapshot != nextSnapshot { snapshot = nextSnapshot }
                if notifyUpdated { onSnapshotUpdated?(nextSnapshot) }
            }
        }
    }

    private(set) lazy var answerEdits = AgentAskUserEdits { [weak self] in self?.publishAnswers($0) }

    /// Keep input feedback independent of the throttled transcript rows.
    func publishAnswers(_ pending: AgentAskUserPendingState?) {
        guard let pending, case let .askUser(displayed)? = snapshot?.pendingInteraction,
              displayed.interaction.id == pending.interaction.id, displayed != pending else { return }
        snapshot?.pendingInteraction = .askUser(pending)
        screenUpdates.redrawNow(objectWillChange)
    }
}
