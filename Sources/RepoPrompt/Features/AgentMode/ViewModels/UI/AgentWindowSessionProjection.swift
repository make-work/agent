import Combine
import Foundation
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
    private let readerScopeID: UUID
    private var handoffTask: Task<Void, Never>?

    init?(_ destination: AgentModeViewModel, tabID: UUID, sessionID: UUID) {
        guard let activation = destination.sessionIndexOwner,
              let workspaceID = activation.workspaceID,
              let manager = destination.workspaceManager, manager.activeWorkspaceID == workspaceID,
              Self.hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID),
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID
              ), writer.scope !== destination.runtimeSessionStore, writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.currentCanonicalHost
        else { return nil }
        let retainedID = host.workspaceActivation?.retainedCarrierSessionID
        let isRetained = retainedID == sessionID
        guard retainedID == nil || isRetained else { return nil }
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
        isSubagent = isRetained && host.workspaceActivation?.savedCarrierSessionID == nil
        draft = destination.ui.sharedSession.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        identity = writer.identity
        readerScopeID = destination.runtimeSessionStore.id
        transcript = AgentRunningSessionTranscript(
            writer: writer,
            title: manager.composeTab(with: tabID)?.name ?? "Agent Session",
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
              destination.runtimeSessionStore.id == readerScopeID,
              destination.sessionIndexStore.isOwnerCurrent(activation),
              !destination.isAwaitingWorkspaceAdoption,
              let manager = destination.workspaceManager, !manager.isSwitchingWorkspace,
              manager.activeWorkspaceID == identity.workspaceID,
              Self.hasExactCarrier(manager, workspaceID: identity.workspaceID, tabID: tabID, sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID)
        else { return nil }
        return destination
    }

    private var currentWriter: AgentSessionRuntimeStore.Writer? {
        guard let destination = selectedDestination,
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: identity.workspaceID
              ), writer.identity == identity, writer.binding.tabID == tabID, writer.currentCanonicalHost != nil
        else { return nil }
        return writer
    }

    var hasInteractiveRoute: Bool {
        currentWriter != nil && destination?.ui.sharedSession.resolveActions?(identity, tabID) != nil
    }

    private var resolvedActions: AgentWindowSessionActions? {
        guard let destination, destination.isAgentModeActive else { return nil }
        return destination.ui.sharedSession.resolveActions?(identity, tabID)
    }

    /// Typing passes false: it needs only the exact writer. Decisions also check routing across all windows.
    private func currentInteractionContext(checksRouting: Bool = true) -> (
        command: AgentSessionRuntimeStore.Command,
        runtime: AgentSessionInteractionRuntime
    )? {
        guard !Task.isCancelled, let writer = currentWriter, destination?.isAgentModeActive == true,
              !checksRouting || resolvedActions != nil,
              let runtime = writer.scope.installedInteractions,
              let command = try? writer.admitCommand().get()
        else { return nil }
        return (command, runtime)
    }

    func isCurrent() -> Bool {
        currentWriter != nil
    }

    var canSend: Bool {
        guard transcript.snapshot != nil, destination?.isAgentModeActive == true else { return false }
        return isRetainedSession || !transcript.isDetached
    }

    func send(_ text: String, expected: AgentSharedTurnTarget? = nil) async -> AgentModeViewModel.UserTurnSubmissionResult {
        guard !Task.isCancelled, let writer = currentWriter, writer.session.hasLoadedPersistedState,
              !writer.session.terminalCommitInProgress,
              expected == nil || expected == AgentSharedTurnTarget(writer.session),
              let actions = resolvedActions
        else {
            return .blocked(message: "Session changed. Check the current chat before sending.")
        }
        let input = PeerInput(reader: self, text: text, turn: AgentSharedTurnTarget(writer.session))
        let result = await actions.submit(text, peerInput: input)
        if result == .submitted {
            input.accepted()
        } else {
            writer.scope.drafts.returnToPeer(input, for: writer.session)
        }
        return result
    }

    /// A queued start can be withdrawn after its editor has cleared. Recover into this
    /// window and exact saved session even if it has been backgrounded in the meantime.
    @MainActor
    private final class PeerInput: AgentPeerComposerInput {
        let id = UUID()
        private weak var reader: AgentWindowSessionProjection?
        private weak var store: AgentWindowSessionStore?
        private let workspaceID: UUID
        private let tabID: UUID
        private let sessionID: UUID
        private let turn: AgentSharedTurnTarget
        let text: String
        private var consumed = false
        private var restored = false

        init(reader: AgentWindowSessionProjection, text: String, turn: AgentSharedTurnTarget) {
            self.reader = reader
            store = reader.destination?.ui.sharedSession
            workspaceID = reader.identity.workspaceID
            tabID = reader.tabID
            sessionID = reader.sessionID
            self.turn = turn
            self.text = text
        }

        func isCurrent(for session: AgentTabSession) -> Bool {
            guard !Task.isCancelled, !restored, !consumed, let reader, reader.currentWriter?.session === session,
                  reader.resolvedActions != nil else { return false }
            return turn.permitsSubmission(to: session)
        }

        func accepted() {
            guard !restored, !consumed else { return }
            consumed = true
            if reader?.draft.text == text { reader?.draft.text = "" }
        }

        func restore() -> Bool {
            guard !restored else { return true }
            restored = true
            // The pane's text goes with the app. The chat saves what it keeps.
            guard !WindowStatesManager.shared.isTerminating else { return false }
            // Text that was never accepted is still in the pane, or was kept when its window closed.
            guard consumed else { return true }
            guard let store, !store.isClosed else { return false }
            let draft = store.draft(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
            draft.text = AgentComposerDraftRestorationReducer.compose(restoredText: text, above: draft.text)
            return true
        }
    }

    @discardableResult
    func stop(_ target: AgentRunCancelTarget) async -> Bool {
        guard !Task.isCancelled, let writer = currentWriter,
              AgentSharedTurnTarget(writer.session).cancellation == target,
              let actions = resolvedActions
        else { return false }
        return await actions.stop(target)
    }

    func reveal() async {
        guard !isRetainedSession, currentWriter != nil, let actions = resolvedActions else { return }
        await actions.reveal?()
    }

    // MARK: - Pending Interaction Resolution

    func isCodexHookApprovalStrictModeEnabled() -> Bool {
        guard let context = currentInteractionContext() else { return true }
        return context.runtime.isCodexHookApprovalStrictModeEnabled(for: context.command.writer.session)
    }

    func submitCodexHookReviewDecision(
        requestID: UUID,
        decision: AgentCodexHookReviewDecision
    ) async throws {
        guard let context = currentInteractionContext() else {
            throw AgentCodexHookReviewResolutionError.staleWriter
        }
        try await context.runtime.submitCodexHookReviewDecision(
            command: context.command,
            requestID: requestID,
            decision: decision
        )
    }

    func submitApplyEditsReviewDecision(reviewID: UUID, decision: ApplyEditsReviewDecision) async {
        guard let context = currentInteractionContext() else { return }
        await context.runtime.submitApplyEditsReviewDecision(
            command: context.command,
            reviewID: reviewID,
            decision: decision
        )
    }

    func submitWorktreeMergeReviewDecision(reviewID: UUID, decision: WorktreeMergeReviewDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitWorktreeMergeReviewDecision(
            command: context.command,
            reviewID: reviewID,
            decision: decision
        )
    }

    func submitApprovalDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitApprovalDecision(
            command: context.command,
            requestID: requestID,
            decision: decision,
            rememberExplicitSessionApproval: true
        )
    }

    func submitPermissionsDecision(requestID: UUID, decision: AgentApprovalDecision) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitPermissionsDecision(
            command: context.command,
            requestID: requestID,
            decision: decision
        )
    }

    func submitMCPElicitationResponse(requestID: UUID, response: AgentMCPElicitationResponse) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitMCPElicitationResponse(
            command: context.command,
            requestID: requestID,
            response: response
        )
    }

    func submitUserInputResponse(requestID: UUID, response: AgentRequestUserInputResponse) {
        guard let context = currentInteractionContext() else { return }
        context.runtime.submitUserInputResponse(
            command: context.command,
            requestID: requestID,
            response: response
        )
    }

    func latestAnswer(interactionID: UUID, questionID: String) -> AgentAskUserDraft? {
        guard let pending = currentWriter?.session.pendingAskUser,
              pending.interaction.id == interactionID,
              pending.interaction.questions.contains(where: { $0.id == questionID })
        else { return nil }
        return pending.draftsByQuestionID[questionID] ?? AgentAskUserDraft()
    }

    func updateAskUserDraft(interactionID: UUID, questionID: String, draft: AgentAskUserDraft) {
        guard let context = currentInteractionContext(checksRouting: false) else { return }
        if context.runtime.updateAskUserDraft(
            command: context.command,
            interactionID: interactionID,
            questionID: questionID,
            draft: draft
        ) {
            transcript.publishAnswers(context.command.writer.session.pendingAskUser)
        }
    }

    func updateAskUserQuestionIndex(interactionID: UUID, index: Int) {
        guard let context = currentInteractionContext(checksRouting: false) else { return }
        if context.runtime.updateAskUserQuestionIndex(
            command: context.command,
            interactionID: interactionID,
            index: index
        ) {
            transcript.publishAnswers(context.command.writer.session.pendingAskUser)
        }
    }

    func resolveAskUserResponse(interactionID: UUID, skipAll: Bool) {
        guard let context = currentInteractionContext() else { return }
        if skipAll {
            context.runtime.skipAskUser(command: context.command, interactionID: interactionID)
        } else {
            _ = try? context.runtime.resolveAskUserResponse(
                command: context.command,
                interactionID: interactionID,
                skipAll: false
            )
        }
    }

    func noteAskUserCardActivity(interactionID: UUID) {
        guard let context = currentInteractionContext(checksRouting: false) else { return }
        context.runtime.noteAskUserCardActivity(command: context.command, interactionID: interactionID)
    }

    // MARK: - Handoff & Continuation

    /// An explicit visit to a detached writer reuses the adoption transaction (for peer workspace hosts)
    /// or gracefully retires a settled retained child/saved host so this window loads the tab locally.
    func resumeHere() async {
        if isRetainedSession {
            await handoffRetainedSessionToLocalTab()
            return
        }
        guard let writer = currentWriter, writer.hasDetachedCanonicalHost,
              let destination, var workspace = destination.workspaceManager?.activeWorkspace,
              workspace.composeTabs.contains(where: { $0.id == tabID && $0.activeAgentSessionID == identity.sessionID })
        else { return }
        workspace.activeComposeTabID = tabID
        await destination.handleWorkspaceSwitch(workspace)
        destination.ui.sharedSession.restoreDraftIfNeeded(writer.session, in: destination)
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
        handoffTask = Task { @MainActor [weak self] in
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
        if let writer = currentWriter {
            guard let host = writer.currentCanonicalHost, writer.hasDetachedCanonicalHost,
                  host.workspaceActivation?.retainedCarrierSessionID == sessionID,
                  host.retainedControlRegistration == nil, writer.session.mcpControlContext == nil,
                  !writer.session.runState.isActive, writer.scope.settlement(for: writer.session).canJoinHostDrain,
                  let owners = destination.preparedSessionRuntimes,
                  owners.claimPreparedRuntimeVisit(sessionID)
            else { return }
            defer { owners.finishPreparedRuntimeVisit(sessionID) }
            let released = await owners.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: false)
            // The writer can leave before host cleanup finishes. Its only release callback
            // may have arrived during this task, so recheck the slot even if the wait expired.
            guard released || writer.scope.sessions[tabID] !== writer.session else { return }
        }

        guard !Task.isCancelled, selectedDestination === destination,
              destination.isAgentModeActive || destination.loadsOpenChatBeforeFirstShow
        else { return }
        switch destination.runtimeSessionStore.resolveWriter(sessionID: sessionID, expectedWorkspaceID: identity.workspaceID) {
        case .unavailable(.absent):
            break
        case let .unique(successor):
            guard successor.identity != identity, successor.binding.tabID == tabID,
                  successor.scope === destination.runtimeSessionStore
                  || Self.canPresent(destination, tabID: tabID, expectedSessionID: sessionID)
            else { return }
        case .conflicting, .unavailable:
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
              hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID),
              case let .unique(writer) = destination.runtimeSessionStore.resolveWriter(
                  sessionID: sessionID, expectedWorkspaceID: workspaceID
              ),
              writer.scope !== destination.runtimeSessionStore,
              writer.binding.tabID == tabID,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID),
              let host = writer.currentCanonicalHost
        else { return false }
        let retainedID = host.workspaceActivation?.retainedCarrierSessionID
        return retainedID == nil || retainedID == sessionID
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

    private var drafts: [DraftKey: AgentWindowSessionDraft] = [:]
    /// Unsent text from closed windows, for the next window that opens the same chat.
    private static var draftsFromClosedWindows: [DraftKey: String] = [:]
    fileprivate private(set) var isClosed = false

    func closeForWindow() {
        detach()
        isClosed = true
        for (key, draft) in drafts {
            Self.draftsFromClosedWindows[key] = AgentComposerDraftRestorationReducer.compose(
                restoredText: draft.text, above: Self.draftsFromClosedWindows[key] ?? ""
            )
        }
        drafts = [:]
    }

    private func existingDraft(_ key: DraftKey) -> AgentWindowSessionDraft? {
        if let draft = drafts[key] { return draft }
        guard !isClosed, let text = Self.draftsFromClosedWindows.removeValue(forKey: key) else { return nil }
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

    /// Restore only after the normal local load has installed the authoritative composer.
    func restoreDraftIfNeeded(_ session: AgentTabSession, in owner: AgentModeViewModel) {
        let tabID = session.tabID
        guard owner.ui.sharedSession === self, current == nil,
              let id = session.activeAgentSessionID, let manager = owner.workspaceManager, let workspace = manager.activeWorkspace,
              let draft = existingDraft(DraftKey(workspaceID: workspace.id, tabID: tabID, sessionID: id)), !draft.text.isEmpty,
              owner.currentTabID == tabID, owner.isAgentModeActive, !owner.hasPreparedForWindowClose, !owner.hasDetachedClosingPresentation,
              !owner.isAwaitingWorkspaceAdoption, owner.sessions[tabID] === session,
              session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative,
              AgentWindowSessionProjection.hasExactCarrier(manager, workspaceID: workspace.id, tabID: tabID, sessionID: id),
              case let .unique(writer) = owner.runtimeSessionStore.resolveWriter(sessionID: id, expectedWorkspaceID: workspace.id),
              writer.scope === owner.runtimeSessionStore, writer.session === session, writer.isCurrent
        else { return }
        let text = draft.text
        if owner.draftRuntime.text(for: tabID) != text {
            owner.restoreComposerDraft(tabID: tabID, text: text, message: "Your window’s draft was restored.", strategy: .prependAlways)
        }
        if draft.text == text, owner.sessions[tabID] === session, writer.isCurrent, owner.draftRuntime.text(for: tabID).hasPrefix(text) {
            draft.text = ""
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
        let readerScope = runtimeSessionStore.id
        let generation = sessionActivationGeneration
        return { [weak self, weak manager] in
            guard let self, let manager, let workspaceID = owner.workspaceID,
                  !hasPreparedForWindowClose, !hasDetachedClosingPresentation,
                  sessionActivationGeneration == generation, runtimeSessionStore.id == readerScope, sessionIndexStore.isOwnerCurrent(owner),
                  manager.activeWorkspaceID == workspaceID, currentTabID == tabID else { return false }
            return AgentWindowSessionProjection.hasExactCarrier(manager, workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
        }
    }

    /// The pane refuses a session whose owner is shutting down, being deleted or ambiguous. Only a
    /// confirmed absence permits the ordinary disk restoration path to acquire a local writer.
    func presentUnavailableSessionIfNeeded(tabID: UUID) -> Bool {
        guard canonicalWorkspaceHostPreparation != nil, sessions[tabID] == nil,
              let sessionID = explicitActiveSessionID(for: tabID) else { return false }
        let resolution = runtimeSessionStore.resolveWriter(sessionID: sessionID)
        let registry = AgentSessionDeletionRegistry.shared
        let blocked = registry.blocksNewOversight(sessionID: sessionID)
        if case .unavailable(.absent) = resolution, !blocked { return false }
        ui.sharedSession.unavailableTabID = tabID
        guard let owner = sessionIndexOwner, let manager = workspaceManager else { return true }
        let isCurrent = sessionSelectionCheck(tabID: tabID, sessionID: sessionID, owner: owner, manager: manager)
        guard isCurrent() else { return true }
        if blocked {
            guard registry.isDeletionInProgress(sessionID: sessionID) else { return true }
            Task { [weak self] in
                guard await registry.waitForDeletionAttemptToSettle(sessionID: sessionID) == nil, isCurrent() else { return }
                self?.onTabChanged(tabID)
            }
            return true
        }
        guard case let .unique(writer) = resolution else { return true }
        // If an idle, settled retained oversight host still holds the claim, retire it for this
        // explicit visit so the tab does not stay stranded on "Session unavailable".
        if writer.scope !== runtimeSessionStore,
           !writer.session.runState.isActive,
           let host = writer.currentCanonicalHost,
           host.workspaceActivation?.retainedCarrierSessionID == sessionID,
           host.retainedControlRegistration == nil,
           writer.session.mcpControlContext == nil,
           writer.scope.settlement(for: writer.session).canJoinHostDrain,
           let owners = preparedSessionRuntimes,
           owners.hasPreparedRuntime(sessionID)
        {
            Task { [weak self] in
                guard let self, isCurrent(), owners.claimPreparedRuntimeVisit(sessionID) else { return }
                defer { owners.finishPreparedRuntimeVisit(sessionID) }
                let released = await owners.releasePreparedOversightOwnerForVisit(
                    sessionID: sessionID,
                    preparingReplacement: false
                )
                guard released, isCurrent(),
                      case .unavailable(.absent) = runtimeSessionStore.resolveWriter(sessionID: sessionID)
                else { return }
                onTabChanged(tabID)
            }
        }
        // Retirement can release the claim while this tab remains selected. Only confirmed
        // absence permits re-entry into normal disk hydration, never another live incarnation.
        ui.sharedSession.releaseObservation = runtimeSessionStore.store.writerRunStateChanges.sink { [weak self, weak scope = writer.scope] ids in
            guard ids.contains(sessionID), scope?.isRetiring != false, let self, isCurrent(),
                  !registry.blocksNewOversight(sessionID: sessionID),
                  case .unavailable(.absent) = runtimeSessionStore.resolveWriter(sessionID: sessionID) else { return }
            onTabChanged(tabID)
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
