import Combine
import Foundation
import os
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

/// App composition resolves these actions for a fresh writer identity on each
/// invocation. The reader never caches a window or keeps its presenter alive.
@MainActor
struct AgentWindowSessionActions {
    typealias Resolver = @MainActor (AgentSessionRuntimeStore.WriterIdentity, UUID) -> AgentWindowSessionActions?
    private let submitText: @MainActor (String, (any AgentPeerComposerInput)?) async -> AgentModeViewModel.UserTurnSubmissionResult
    let stop: @MainActor (AgentRunCancelTarget) async -> Bool
    let reveal: (@MainActor () async -> Void)?

    init(
        submit: @escaping @MainActor (String, (any AgentPeerComposerInput)?) async -> AgentModeViewModel.UserTurnSubmissionResult,
        stop: @escaping @MainActor (AgentRunCancelTarget) async -> Bool,
        reveal: (@MainActor () async -> Void)? = nil
    ) {
        submitText = submit
        self.stop = stop
        self.reveal = reveal
    }

    func submit(
        _ text: String,
        peerInput: (any AgentPeerComposerInput)? = nil
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        await submitText(text, peerInput)
    }
}

/// A window can follow an exact writer without acquiring its mutable session,
/// registering another endpoint or replacing its interactive presentation.
@MainActor
final class AgentWindowSessionProjection: Identifiable {
    let id = UUID()
    let tabID: UUID
    let sessionID: UUID
    let isRetainedSession: Bool
    let isSubagent: Bool
    let draft: AgentWindowSessionDraft
    let transcript: AgentRunningSessionTranscript
    let revealRequests: AnyPublisher<UUID, Never>
    private let identity: AgentSessionRuntimeStore.WriterIdentity
    private weak var destination: AgentModeViewModel?
    private let activation: AgentModeViewModel.SessionIndexOwner
    private let readerHostID: ObjectIdentifier
    private var handoffTask: Task<Void, Never>?

    init?(_ destination: AgentModeViewModel, tabID: UUID, sessionID: UUID) {
        guard let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              let manager = destination.workspaceManager, manager.activeWorkspaceID == workspaceID,
              Self.hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID),
              destination.sessions[tabID] == nil
        else { return nil }
        _ = destination.sessionDirectory.flushPendingBatch()
        guard !AgentSessionDeletionRegistry.blocksNewOversightSnapshot(sessionID: sessionID),
              let entry = destination.sessionDirectory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID),
              (entry.bindingTabID ?? entry.tabID) == tabID,
              let writerIdentity = entry.writerIdentity
        else { return nil }
        if let localScopeID = destination.w25EnsureScopeIDCached(), entry.scopeID == localScopeID {
            return nil
        }
        let isRetained = entry.isRetainedChild
        // Rows of an independent session are cleared for good once this tab shows another chat.
        let selectionIsCurrent = isRetained
            ? destination.sessionSelectionCheck(tabID: tabID, sessionID: sessionID, owner: activation, manager: manager) : nil
        guard selectionIsCurrent?() != false else { return nil }
        self.destination = destination
        revealRequests = destination.notificationAttention.revealRequests.eraseToAnyPublisher()
        self.activation = activation
        self.tabID = tabID
        self.sessionID = sessionID
        isRetainedSession = isRetained
        isSubagent = isRetained && (entry.parentSessionID != nil || entry.createdByOverseerSessionID != nil)
        draft = destination.ui.sharedSession.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        identity = writerIdentity
        readerHostID = ObjectIdentifier(destination.runtimeHost)
        transcript = AgentRunningSessionTranscript(
            writerIdentity: writerIdentity,
            title: manager.composeTab(with: tabID)?.name ?? entry.title ?? "Agent Session",
            initialIsLoading: !entry.hasLoadedPersistedState,
            screenUpdates: destination.ui.screenUpdates,
            carrierChanges: isRetained ? manager.$workspaces.dropFirst().map { _ in () }.eraseToAnyPublisher() : nil,
            selectionIsCurrent: selectionIsCurrent
        )
        transcript.onSnapshotUpdated = { [weak self] snapshot in
            self?.handleSnapshotUpdated(snapshot)
        }
        transcript.onWriterReleased = { [weak self] in
            self?.handleWriterReleased()
        }
    }

    func cancelPendingHandoff() {
        handoffTask?.cancel()
        handoffTask = nil
    }

    fileprivate static func hasExactCarrier(
        _ manager: WorkspaceManagerViewModel, workspaceID: UUID, tabID: UUID, sessionID: UUID
    ) -> Bool {
        // The index includes stashes and hidden workspaces, excluding retired copies.
        let matches = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID])
        guard matches.count == 1, let carrier = matches.first else { return false }
        return carrier.workspaceID == workspaceID && carrier.stashedTabID == nil
            && carrier.tab.id == tabID && carrier.tab.activeAgentSessionID == sessionID
    }

    private var selectedDestination: AgentModeViewModel? {
        guard let destination, !destination.hasPreparedForWindowClose, !destination.hasDetachedClosingPresentation,
              destination.ui.sharedSession.current === self, destination.currentTabID == tabID,
              ObjectIdentifier(destination.runtimeHost) == readerHostID,
              destination.sessionIndexStore.isOwnerCurrent(activation),
              !destination.isAwaitingWorkspaceAdoption,
              let manager = destination.workspaceManager, !manager.isSwitchingWorkspace,
              manager.activeWorkspaceID == identity.workspaceID,
              Self.hasExactCarrier(manager, workspaceID: identity.workspaceID, tabID: tabID, sessionID: sessionID)
        else { return nil }
        return destination
    }

    private var isWriterCurrentInDirectory: Bool {
        guard let destination else { return false }
        _ = destination.sessionDirectory.flushPendingBatch()
        guard !AgentSessionDeletionRegistry.blocksNewOversightSnapshot(sessionID: sessionID),
              let entry = destination.sessionDirectory.uniqueEntry(
                  forSessionID: sessionID,
                  workspaceID: identity.workspaceID
              ),
              entry.writerIdentity == identity,
              (entry.bindingTabID ?? entry.tabID) == tabID
        else { return false }
        return true
    }

    var hasInteractiveRoute: Bool {
        isCurrent() && destination?.ui.sharedSession.resolveActions?(identity, tabID) != nil
    }

    private var resolvedActions: AgentWindowSessionActions? {
        guard let destination, destination.isAgentModeActive else { return nil }
        return destination.ui.sharedSession.resolveActions?(identity, tabID)
    }

    private func canInvokeInteraction(checksRouting: Bool = true) -> Bool {
        guard !Task.isCancelled, isCurrent(), destination?.isAgentModeActive == true else { return false }
        return !checksRouting || resolvedActions != nil
    }

    func isCurrent() -> Bool {
        selectedDestination != nil && isWriterCurrentInDirectory
    }

    var canSend: Bool {
        guard transcript.snapshot != nil, destination?.isAgentModeActive == true else { return false }
        return isRetainedSession || !transcript.isDetached
    }

    /// Empties the field in the same step as the key press. What is typed from then on is the next draft.
    func takeDraft(_ text: String) -> Bool {
        guard draft.text == text else { return false }
        draft.text = ""
        return true
    }

    /// The text comes back above newer typing. A window that closed meanwhile leaves it for the next one.
    private func giveBack(_ text: String, to store: AgentWindowSessionStore?) {
        let workspaceID = identity.workspaceID
        if let store, store.enqueuePeerInputRestore(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, text: text) {
            store.drainPeerInputEdits()
        } else {
            let unsentTextStore = store?.unsentTextStore ?? AgentUnsentTextStore.shared
            unsentTextStore.keep(text, ofChat: sessionID, in: workspaceID)
        }
    }

    /// From here on the message belongs to the send. Only a refusal gives it back, and only once.
    func send(
        _ text: String, expected: AgentSharedTurnTarget? = nil, tookDraft: Bool? = nil
    ) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard !Task.isCancelled, isCurrent(), let actions = resolvedActions else {
            if tookDraft == true {
                giveBack(text, to: destination?.ui.sharedSession)
            }
            return .blocked(message: "Session changed. Check the current chat before sending.")
        }
        let workspaceID = identity.workspaceID
        let tabID = tabID
        let sessionID = sessionID
        let store = destination?.ui.sharedSession
        let tookDraft = tookDraft ?? takeDraft(text)
        let windowStates = WindowStatesManager.shared
        let gate = AgentW25MainSelectionGate(
            isCurrentOnMain: true,
            isClosedOrTerminating: windowStates.isTerminatingSnapshot || (store?.isClosedSnapshot ?? true),
            isClosedProvider: { [weak store, windowStates] in
                windowStates.isTerminatingSnapshot || (store?.isClosedSnapshot ?? true)
            },
            onRestore: { [weak store] restoredText in
                store?.enqueuePeerInputRestore(
                    workspaceID: workspaceID,
                    tabID: tabID,
                    sessionID: sessionID,
                    text: restoredText
                ) ?? false
            }
        )
        guard let prepared = await AgentSessionRuntimeStore.w25PrepareSharedSend(
            identity: identity,
            tabID: tabID,
            expected: expected,
            text: text,
            tookDraft: tookDraft,
            gate: gate
        ) else {
            if tookDraft {
                giveBack(text, to: store)
            }
            return .blocked(message: "Session changed. Check the current chat before sending.")
        }
        gate.update(
            isCurrentOnMain: isCurrent() && resolvedActions != nil,
            isClosedOrTerminating: WindowStatesManager.shared.isTerminatingSnapshot || (store?.isClosedSnapshot ?? true)
        )
        let result = await actions.submit(text, peerInput: prepared.peerInput)
        gate.update(isClosedOrTerminating: WindowStatesManager.shared.isTerminatingSnapshot || (store?.isClosedSnapshot ?? true))
        let isSettled = await AgentSessionRuntimeStore.w25FinishSharedSend(
            identity: identity,
            peerInput: prepared.peerInput,
            submitted: result == .submitted
        )
        if isSettled {
            store?.drainPeerInputEdits()
        } else {
            giveBack(text, to: store)
        }
        return result
    }

    @discardableResult
    func stop(_ target: AgentRunCancelTarget) async -> Bool {
        guard !Task.isCancelled, isCurrent(), let actions = resolvedActions else { return false }
        guard await AgentSessionRuntimeStore.w25MatchesCancelTarget(
            identity: identity,
            tabID: tabID,
            target: target
        ) else { return false }
        return await actions.stop(target)
    }

    func reveal() async {
        guard !isRetainedSession, isCurrent(), let actions = resolvedActions else { return }
        await actions.reveal?()
    }

    // MARK: - Pending Interaction Resolution

    func isCodexHookApprovalStrictModeEnabled() -> Bool {
        guard canInvokeInteraction() else { return true }
        if case let .codexHookReview(_, isStrictModeEnabled) = transcript.snapshot?.pendingInteraction {
            return isStrictModeEnabled
        }
        return true
    }

    func submitCodexHookReviewDecision(
        requestID: UUID,
        decision: AgentCodexHookReviewDecision
    ) async throws {
        guard canInvokeInteraction() else {
            throw AgentCodexHookReviewResolutionError.staleWriter
        }
        try await AgentSessionRuntimeStore.w25SubmitCodexHookReviewDecision(
            identity: identity,
            tabID: tabID,
            requestID: requestID,
            decision: decision
        )
    }

    func submitApplyEditsReviewDecision(reviewID: UUID, decision: ApplyEditsReviewDecision) async {
        guard canInvokeInteraction() else { return }
        await AgentSessionRuntimeStore.w25SubmitApplyEditsReviewDecision(
            identity: identity,
            tabID: tabID,
            reviewID: reviewID,
            decision: decision
        )
    }

    func submitWorktreeMergeReviewDecision(reviewID: UUID, decision: WorktreeMergeReviewDecision) {
        guard canInvokeInteraction() else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25SubmitWorktreeMergeReviewDecision(
                identity: identity,
                tabID: tabID,
                reviewID: reviewID,
                decision: decision
            )
        }
    }

    func submitApprovalDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard canInvokeInteraction() else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25SubmitApprovalDecision(
                identity: identity,
                tabID: tabID,
                requestID: requestID,
                decision: decision
            )
        }
    }

    func submitPermissionsDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard canInvokeInteraction() else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25SubmitPermissionsDecision(
                identity: identity,
                tabID: tabID,
                requestID: requestID,
                decision: decision
            )
        }
    }

    func submitMCPElicitationResponse(requestID: UUID, response: AgentMCPElicitationResponse) {
        guard canInvokeInteraction() else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25SubmitMCPElicitationResponse(
                identity: identity,
                tabID: tabID,
                requestID: requestID,
                response: response
            )
        }
    }

    func submitUserInputResponse(requestID: UUID, response: AgentRequestUserInputResponse) {
        guard canInvokeInteraction() else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25SubmitUserInputResponse(
                identity: identity,
                tabID: tabID,
                requestID: requestID,
                response: response
            )
        }
    }

    private func shownQuestion(_ interactionID: UUID) -> AgentAskUserPendingState? {
        guard case let .askUser(pending)? = transcript.snapshot?.pendingInteraction,
              pending.id == interactionID else { return nil }
        return pending
    }

    func latestAnswer(interactionID: UUID, questionID: String) -> AgentAskUserDraft? {
        guard isCurrent(), let pending = shownQuestion(interactionID),
              pending.interaction.questions.contains(where: { $0.id == questionID })
        else { return nil }
        return pending.draftsByQuestionID[questionID] ?? AgentAskUserDraft()
    }

    func updateAskUserDraft(interactionID: UUID, questionID: String, draft: AgentAskUserDraft) {
        guard canInvokeInteraction(checksRouting: false), var pending = shownQuestion(interactionID) else { return }
        let base = pending.draftsByQuestionID[questionID] ?? AgentAskUserDraft()
        pending.draftsByQuestionID[questionID] = draft
        let identity = identity
        let tabID = tabID
        transcript.answerEdits.edit(pending) {
            await AgentSessionRuntimeStore.w25UpdateAskUserDraft(
                identity: identity,
                tabID: tabID,
                interactionID: interactionID,
                questionID: questionID,
                draft: draft, editing: base
            )
        }
    }

    func updateAskUserQuestionIndex(interactionID: UUID, index: Int) {
        guard canInvokeInteraction(checksRouting: false), var pending = shownQuestion(interactionID) else { return }
        pending.currentQuestionIndex = index
        let identity = identity
        let tabID = tabID
        transcript.answerEdits.edit(pending) {
            await AgentSessionRuntimeStore.w25UpdateAskUserQuestionIndex(
                identity: identity,
                tabID: tabID,
                interactionID: interactionID,
                index: index
            )
        }
    }

    func resolveAskUserResponse(interactionID: UUID, skipAll: Bool) {
        guard canInvokeInteraction(), let pending = shownQuestion(interactionID) else { return }
        let identity = identity
        let tabID = tabID
        transcript.answerEdits.submit {
            await AgentSessionRuntimeStore.w25ResolveAskUserResponse(
                identity: identity,
                tabID: tabID,
                interactionID: interactionID,
                shown: skipAll ? nil : pending.draftsByQuestionID
            )
        }
    }

    func noteAskUserCardActivity(interactionID: UUID) {
        guard canInvokeInteraction(checksRouting: false) else { return }
        let identity = identity
        let tabID = tabID
        Task {
            await AgentSessionRuntimeStore.w25NoteAskUserCardActivity(
                identity: identity,
                tabID: tabID,
                interactionID: interactionID
            )
        }
    }

    // MARK: - Handoff & Continuation

    /// An explicit visit to a detached writer reuses the adoption transaction (for peer workspace hosts)
    /// or gracefully retires a settled retained child/saved host so this window loads the tab locally.
    @discardableResult
    func resumeHere() async -> Bool {
        if isRetainedSession {
            await handoffRetainedSessionToLocalTab()
            return true
        }
        guard isCurrent(),
              await AgentSessionRuntimeStore.w25HasDetachedCanonicalHost(identity: identity, tabID: tabID),
              let destination,
              var workspace = destination.workspaceManager?.activeWorkspace,
              workspace.composeTabs.contains(where: { $0.id == tabID && $0.activeAgentSessionID == identity.sessionID })
        else { return false }
        workspace.activeComposeTabID = tabID
        await destination.handleWorkspaceSwitch(workspace)
        await destination.ui.sharedSession.restoreDraftIfNeeded(
            tabID: tabID,
            expectedSessionID: identity.sessionID,
            in: destination
        )
        return !destination.isAwaitingWorkspaceAdoption
            && destination.runtimeHost.w25_cachedTabSnapshot(for: tabID)?.writerIdentity == identity
    }

    private func handleSnapshotUpdated(_ snapshot: AgentRunningSessionTranscript.Snapshot) {
        guard isRetainedSession, !snapshot.runState.isActive, snapshot.canHandOffToLocalTab else { return }
        scheduleAutomaticHandoffIfNeeded()
    }

    private func handleWriterReleased() {
        guard isRetainedSession else { return }
        scheduleAutomaticHandoffIfNeeded()
    }

    /// A handoff that came due during a workspace switch was skipped. A refused switch leaves this pane selected.
    func retryHandoffAfterWorkspaceSwitch() {
        if let snapshot = transcript.snapshot {
            handleSnapshotUpdated(snapshot)
        } else {
            handleWriterReleased()
        }
    }

    fileprivate func scheduleAutomaticHandoffIfNeeded() {
        guard isRetainedSession, handoffTask == nil else { return }
        handoffTask = Task { [weak self] in
            defer { self?.handoffTask = nil }
            await self?.handoffRetainedSessionToLocalTab()
        }
    }

    private func handoffRetainedSessionToLocalTab() async {
        guard !Task.isCancelled, isRetainedSession,
              let destination = selectedDestination,
              destination.isAgentModeActive || destination.loadsOpenChatBeforeFirstShow
        else { return }

        // Only retire the original writer. A sibling may already have taken the visit.
        if isWriterCurrentInDirectory {
            let released = await AgentSessionRuntimeStore.w25ReleaseRetainedHostForVisit(
                identity: identity,
                tabID: tabID,
                sessionID: sessionID,
                preparedSessionRuntimes: destination.preparedSessionRuntimes
            )
            guard released else { return }
        }

        guard !Task.isCancelled, selectedDestination === destination,
              destination.isAgentModeActive || destination.loadsOpenChatBeforeFirstShow
        else { return }
        let postStatus = await destination.runtimeHost.w25CheckPostHandoffWriterStatus(
            sessionID: sessionID,
            expectedWorkspaceID: identity.workspaceID,
            previousIdentity: identity,
            tabID: tabID
        )
        guard postStatus.shouldReenterSelection else { return }
        if postStatus.needsCanPresentCheck,
           !Self.canPresent(destination, tabID: tabID, expectedSessionID: sessionID)
        {
            return
        }
        // Re-run selection from the current binding. The old projection cannot authorize the new writer.
        destination.onTabChanged(tabID)
    }

    static func canPresent(_ destination: AgentModeViewModel, tabID: UUID, expectedSessionID: UUID?) -> Bool {
        guard destination.canonicalWorkspaceHostPreparation != nil,
              destination.sessions[tabID] == nil,
              let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              let manager = destination.workspaceManager, manager.activeWorkspaceID == workspaceID,
              let sessionID = expectedSessionID ?? manager.activeAgentSessionID(forTabID: tabID),
              hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        else { return false }
        _ = destination.sessionDirectory.flushPendingBatch()
        guard !AgentSessionDeletionRegistry.blocksNewOversightSnapshot(sessionID: sessionID),
              let entry = destination.sessionDirectory.uniqueEntry(forSessionID: sessionID, workspaceID: workspaceID),
              (entry.bindingTabID ?? entry.tabID) == tabID,
              entry.writerIdentity != nil
        else { return false }
        if let localScopeID = destination.w25EnsureScopeIDCached(), entry.scopeID == localScopeID {
            return false
        }
        return true
    }
}

@MainActor
final class AgentWindowSessionDraft: ObservableObject {
    @Published var text = ""
}

@MainActor
final class AgentWindowSessionStore: ObservableObject {
    var resolveActions: AgentWindowSessionActions.Resolver?
    /// The window owns the text across host changes. It never carries an action or a writer identity.
    private struct DraftKey: Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
    }

    private struct PeerEditQueueState {
        var isClosed = false
        var pending: [(DraftKey, String)] = []
        var isDrainScheduled = false
    }

    private nonisolated let peerEditQueue = OSAllocatedUnfairLock(initialState: PeerEditQueueState())
    private var drafts: [DraftKey: AgentWindowSessionDraft] = [:]
    private var restoringDraftTasks: [DraftKey: Task<Void, Never>] = [:]
    /// Keeps the text of a closed window for the next one that opens the same chat, also after a restart.
    var unsentTextStore = AgentUnsentTextStore.shared

    nonisolated var isClosedSnapshot: Bool {
        peerEditQueue.withLock(\.isClosed)
    }

    func closeForWindow() {
        saveDrafts()
        detach()
    }

    /// Before the window closes or the app quits. A later return is refused, so its writer keeps the text.
    func saveDrafts() {
        // Seal before draining so no later return can miss the replacement reader.
        peerEditQueue.withLock { $0.isClosed = true }
        drainPeerInputEdits()
        for (key, draft) in drafts {
            unsentTextStore.keep(draft.text, ofChat: key.sessionID, in: key.workspaceID)
        }
        drafts = [:]
    }

    private func existingDraft(_ key: DraftKey) -> AgentWindowSessionDraft? {
        if let draft = drafts[key] { return draft }
        guard !isClosedSnapshot else { return nil }
        let text = unsentTextStore.takeKept(ofChat: key.sessionID, in: key.workspaceID).reduce("") {
            AgentComposerDraftRestorationReducer.compose(restoredText: $1, above: $0)
        }
        guard !text.isEmpty else { return nil }
        let draft = AgentWindowSessionDraft()
        draft.text = text
        drafts[key] = draft
        return draft
    }

    func draft(workspaceID: UUID, tabID: UUID, sessionID: UUID) -> AgentWindowSessionDraft {
        let key = DraftKey(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        if let existing = existingDraft(key) { return existing }
        let draft = AgentWindowSessionDraft()
        drafts[key] = draft
        return draft
    }

    @discardableResult
    nonisolated func enqueuePeerInputRestore(
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID,
        text: String
    ) -> Bool {
        let admission = peerEditQueue.withLock { state -> (accepted: Bool, schedule: Bool) in
            guard !state.isClosed else { return (false, false) }
            state.pending.append((DraftKey(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID), text))
            guard !state.isDrainScheduled else { return (true, false) }
            state.isDrainScheduled = true
            return (true, true)
        }
        if admission.schedule {
            Task { await self.drainPeerInputEdits() }
        }
        return admission.accepted
    }

    fileprivate func drainPeerInputEdits() {
        while true {
            let batch = peerEditQueue.withLock { state -> [(DraftKey, String)] in
                if state.pending.isEmpty {
                    state.isDrainScheduled = false
                    return []
                }
                let items = state.pending
                state.pending.removeAll(keepingCapacity: true)
                return items
            }
            guard !batch.isEmpty else { return }
            for (key, text) in batch {
                let draft = draft(workspaceID: key.workspaceID, tabID: key.tabID, sessionID: key.sessionID)
                draft.text = AgentComposerDraftRestorationReducer.compose(restoredText: text, above: draft.text)
            }
        }
    }

    /// Restore only after the normal local load has installed the authoritative composer.
    func restoreDraftIfNeeded(_ session: AgentTabSession, in owner: AgentModeViewModel) {
        guard let tabID = owner.sessions.first(where: { $0.value === session })?.key else { return }
        Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            await restoreDraftIfNeeded(tabID: tabID, expectedSessionID: nil, in: owner)
        }
    }

    func restoreDraftIfNeeded(tabID: UUID, expectedSessionID: UUID?, in owner: AgentModeViewModel) async {
        guard owner.ui.sharedSession === self, current == nil,
              let manager = owner.workspaceManager, let workspace = manager.activeWorkspace,
              owner.currentTabID == tabID, owner.isAgentModeActive,
              !owner.hasPreparedForWindowClose, !owner.hasDetachedClosingPresentation,
              !owner.isAwaitingWorkspaceAdoption, owner.sessions[tabID] != nil
        else { return }
        let candidateSessionID = expectedSessionID ?? manager.activeAgentSessionID(forTabID: tabID)
        guard let sessionID = candidateSessionID else { return }
        let draftKey = DraftKey(workspaceID: workspace.id, tabID: tabID, sessionID: sessionID)
        if let existingTask = restoringDraftTasks[draftKey] {
            await existingTask.value
            return
        }
        guard let draft = existingDraft(draftKey),
              !draft.text.isEmpty,
              AgentWindowSessionProjection.hasExactCarrier(
                  manager,
                  workspaceID: workspace.id,
                  tabID: tabID,
                  sessionID: sessionID
              )
        else { return }
        let task = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            await performRestoreDraft(
                draft: draft,
                tabID: tabID,
                sessionID: sessionID,
                workspaceID: workspace.id,
                in: owner
            )
        }
        restoringDraftTasks[draftKey] = task
        await task.value
        if restoringDraftTasks[draftKey] == task {
            restoringDraftTasks.removeValue(forKey: draftKey)
        }
    }

    private func performRestoreDraft(
        draft: AgentWindowSessionDraft,
        tabID: UUID,
        sessionID: UUID,
        workspaceID: UUID,
        in owner: AgentModeViewModel
    ) async {
        guard let manager = owner.workspaceManager else { return }
        guard current == nil, owner.currentTabID == tabID, owner.isAgentModeActive,
              !owner.hasPreparedForWindowClose, !owner.hasDetachedClosingPresentation,
              !owner.isAwaitingWorkspaceAdoption,
              AgentWindowSessionProjection.hasExactCarrier(
                  manager,
                  workspaceID: workspaceID,
                  tabID: tabID,
                  sessionID: sessionID
              )
        else { return }
        let host = owner.runtimeHost
        transferDraft(draft, to: host, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        await host.w25DrainPendingDraftOps()
        drainPeerInputEdits()
    }

    /// Move ownership in one main-actor turn. Close and quit drain the host's draft queue,
    /// so the window can only save edits made after this transfer.
    func transferDraft(_ draft: AgentWindowSessionDraft, to host: AgentSessionRuntimeHost, workspaceID: UUID, tabID: UUID, sessionID: UUID) {
        let text = draft.text
        guard !isClosedSnapshot, !text.isEmpty else { return }
        let store = unsentTextStore
        draft.text = ""
        host.w25EnqueueDraftOp { [self] host in
            guard host.w25TabHolds(sessionID, in: workspaceID, tabID: tabID),
                  let session = host.scope.sessions[tabID], !session.bindingTransitionInProgress,
                  session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative
            else {
                if !enqueuePeerInputRestore(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID, text: text) {
                    store.keep(text, ofChat: sessionID, in: workspaceID)
                }
                return
            }
            guard host.scope.drafts.text(for: tabID) != text else { return }
            host.scope.drafts.restore(tabID: tabID, text: text, message: "Your window’s draft was restored.", strategy: .prependAlways)
        }
    }

    @Published private(set) var current: AgentWindowSessionProjection?
    @Published var unavailableTabID: UUID?
    fileprivate var releaseObservation: AnyCancellable?

    func detach() {
        current?.cancelPendingHandoff()
        if current != nil { current = nil }
        releaseObservation = nil
        if unavailableTabID != nil { unavailableTabID = nil }
        drafts = drafts.filter { !$0.value.text.isEmpty }
    }

    func attach(_ projection: AgentWindowSessionProjection) {
        current?.cancelPendingHandoff()
        releaseObservation = nil
        if unavailableTabID != nil { unavailableTabID = nil }
        current = projection
        if projection.isRetainedSession,
           let snapshot = projection.transcript.snapshot,
           !snapshot.runState.isActive,
           snapshot.canHandOffToLocalTab
        {
            projection.scheduleAutomaticHandoffIfNeeded()
        }
    }
}

extension AgentModeViewModel {
    /// Whether this tab still selects this chat. Unlike the pane's own check, it stays true through
    /// a workspace switch that may yet be refused.
    fileprivate func sessionSelectionCheck(
        tabID: UUID, sessionID: UUID, owner: SessionIndexOwner, manager: WorkspaceManagerViewModel
    ) -> @MainActor () -> Bool {
        let readerHostID = ObjectIdentifier(runtimeHost)
        let generation = sessionActivationGeneration
        return { [weak self, weak manager] in
            guard let self, let manager, let workspaceID = owner.workspaceID,
                  !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
                  sessionActivationGeneration == generation, ObjectIdentifier(runtimeHost) == readerHostID,
                  sessionIndexStore.isOwnerCurrent(owner),
                  manager.activeWorkspaceID == workspaceID, currentTabID == tabID else { return false }
            return AgentWindowSessionProjection.hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        }
    }

    /// The pane refuses a session whose owner is shutting down, being deleted or ambiguous. Only a
    /// confirmed absence permits the ordinary disk restoration path to acquire a local writer.
    func presentUnavailableSessionIfNeeded(tabID: UUID) -> Bool {
        guard canonicalWorkspaceHostPreparation != nil,
              sessions[tabID] == nil,
              runtimeHost.w25_cachedTabSnapshot(for: tabID) == nil,
              let sessionID = explicitActiveSessionID(for: tabID) else { return false }
        let blocked = AgentSessionDeletionRegistry.blocksNewOversightSnapshot(sessionID: sessionID)
        _ = sessionDirectory.flushPendingBatch()
        let localScopeID = w25EnsureScopeIDCached()
        let entries = sessionDirectory.entries(forSessionID: sessionID).filter {
            localScopeID == nil || $0.scopeID != localScopeID
        }
        guard !entries.isEmpty || blocked else { return false }
        ui.sharedSession.unavailableTabID = tabID
        guard let owner = sessionIndexOwner, let manager = workspaceManager else { return true }
        let isCurrent = sessionSelectionCheck(tabID: tabID, sessionID: sessionID, owner: owner, manager: manager)
        guard isCurrent() else { return true }
        let host = runtimeHost
        let owners = preparedSessionRuntimes
        let recoveryTask = Task { [weak self] in
            // The deletion may already have failed by the time this task starts.
            let recovered = if blocked {
                await AgentSessionDeletionRegistry.shared.waitForDeletionAttemptToSettle(sessionID: sessionID) == nil
            } else {
                await host.w25WaitForUnavailableSessionRecovery(sessionID: sessionID, preparedSessionRuntimes: owners)
            }
            guard !Task.isCancelled, recovered, let self, isCurrent() else { return }
            onTabChanged(tabID)
        }
        ui.sharedSession.releaseObservation = AnyCancellable {
            recoveryTask.cancel()
        }
        return true
    }

    func presentSharedSessionIfNeeded(tabID: UUID) -> Bool {
        guard canonicalWorkspaceHostPreparation != nil, sessions[tabID] == nil,
              let sessionID = explicitActiveSessionID(for: tabID),
              let projection = AgentWindowSessionProjection(self, tabID: tabID, sessionID: sessionID)
        else { return false }
        ui.sharedSession.attach(projection)
        return true
    }
}
