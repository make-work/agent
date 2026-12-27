import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

package struct AgentSessionPersistenceFailure: Error, Equatable {
    package enum Operation: String, Equatable { case save, delete }
    package let operation: Operation
    package let tabID: UUID
    package let message: String

    package init(operation: Operation, tabID: UUID, message: String) {
        self.operation = operation
        self.tabID = tabID
        self.message = message
    }
}

package enum AgentSessionSaveResult {
    case saved, notRequired
    case deferred(String)
    case failed(AgentSessionPersistenceFailure)
}

package enum AgentSessionSaveKind {
    case required, periodic, quitting
}

package enum AgentSessionSaveCoreResult {
    case durablySaved(AgentSessionRestorationBindingToken)
    case notRequired
    case deferred(String)
    case failed(AgentSessionPersistenceFailure)
}

/// Owns the save transaction and scheduling independently of optional presentation.
/// Composition supplies existing carrier/catalog admission, never a callback that saves via a VM.
/// The prepared-host cutover replaces its UI catalog adapter with the domain catalog adapter.
@AgentSessionActor
package final class AgentSessionPersistenceRuntime {
    package typealias TabSession = AgentTabSession
    package typealias SessionSaveCommitToken = AgentSessionSaveCommitToken
    package typealias RequiredSavePhase = AgentSessionRequiredSavePhase
    package typealias Saver = AgentSessionPayloadWriter.Saver
    package typealias Debounce = @AgentSessionActor () async throws -> Void

    /// Existing owner saves resolve their writer normally. A command's required write can only
    /// narrow that authority to the claim captured before any queue or preparation suspension.
    package enum WriterExpectation {
        case currentOwner
        case exact(AgentSessionRuntimeStore.Writer)
    }

    private func permits(_ expectation: WriterExpectation, tabID: UUID) -> Bool {
        switch expectation {
        case .currentOwner: true
        case let .exact(writer):
            writer.scope === scope && sessions[tabID] === writer.session
                && writer.session.tabID == tabID && writer.isCurrent
        }
    }

    package struct Admission {
        package let sessionID: UUID
        package let creation: AgentSessionCreationHandle?

        package init(sessionID: UUID, creation: AgentSessionCreationHandle?) {
            self.sessionID = sessionID
            self.creation = creation
        }
    }

    /// A point read from the existing canonical authority. No cached workspace or new catalog
    /// is kept here; IO placement is re-read before the write and before acknowledgment.
    package struct CanonicalStorage {
        package typealias WorkspaceReader = @Sendable (UUID) async -> (any AgentSessionWorkspaceTarget)?

        package let workspaceID: UUID
        package let readWorkspace: WorkspaceReader

        package init(workspaceID: UUID, readWorkspace: @escaping WorkspaceReader) {
            self.workspaceID = workspaceID
            self.readWorkspace = readWorkspace
        }
    }

    @AgentSessionActor
    package struct Composition {
        package typealias WorkspaceLookup = @AgentSessionActor () -> (any AgentSessionWorkspaceTarget)?
        package typealias WorkspaceByIDLookup = @AgentSessionActor (UUID) -> (any AgentSessionWorkspaceTarget)?
        package typealias DisplayNameLookup = @AgentSessionActor (UUID) -> String
        package typealias Flag = @AgentSessionActor () -> Bool
        package typealias SaveAdmissionCheck = @AgentSessionActor (AgentTabSession) -> String?
        package typealias CreationCurrencyCheck = @AgentSessionActor (AgentSessionCreationHandle) -> Bool
        package typealias BindingAdmitter = @AgentSessionActor (AgentTabSession) async -> Admission?
        package typealias CanonicalDisplayNameLookup = @Sendable (any AgentSessionWorkspaceTarget, UUID) -> String?

        package let workspace: WorkspaceLookup
        package let workspaceWithID: WorkspaceByIDLookup
        package let displayName: DisplayNameLookup
        package let isSuppressed: Flag
        package let bypassesSuppression: Flag
        package let isPreparedSavedHost: Flag
        package var saveAdmission: SaveAdmissionCheck = { _ in nil }
        package let creationIsCurrent: CreationCurrencyCheck
        package let admitBinding: BindingAdmitter
        package var isRestoringConfiguration: Flag = { false }
        package var canonicalStorage: CanonicalStorage?
        package var canonicalDisplayName: CanonicalDisplayNameLookup?

        package init(
            workspace: @escaping WorkspaceLookup,
            workspaceWithID: @escaping WorkspaceByIDLookup,
            displayName: @escaping DisplayNameLookup,
            isSuppressed: @escaping Flag,
            bypassesSuppression: @escaping Flag,
            isPreparedSavedHost: @escaping Flag,
            saveAdmission: @escaping SaveAdmissionCheck = { _ in nil },
            creationIsCurrent: @escaping CreationCurrencyCheck,
            admitBinding: @escaping BindingAdmitter,
            isRestoringConfiguration: @escaping Flag = { false },
            canonicalStorage: CanonicalStorage? = nil,
            canonicalDisplayName: CanonicalDisplayNameLookup? = nil
        ) {
            self.workspace = workspace
            self.workspaceWithID = workspaceWithID
            self.displayName = displayName
            self.isSuppressed = isSuppressed
            self.bypassesSuppression = bypassesSuppression
            self.isPreparedSavedHost = isPreparedSavedHost
            self.saveAdmission = saveAdmission
            self.creationIsCurrent = creationIsCurrent
            self.admitBinding = admitBinding
            self.isRestoringConfiguration = isRestoringConfiguration
            self.canonicalStorage = canonicalStorage
            self.canonicalDisplayName = canonicalDisplayName
        }

        package static func withValues(
            workspace: (any AgentSessionWorkspaceTarget)? = nil,
            displayName: String = AgentSessionRestoreSupport.normalizedSessionTitle(nil),
            isSuppressed: Bool = false,
            bypassesSuppression: Bool = false,
            isPreparedSavedHost: Bool = true,
            isRestoringConfiguration: Bool = false,
            saveAdmission: @escaping SaveAdmissionCheck = { _ in nil },
            creationIsCurrent: @escaping CreationCurrencyCheck,
            admitBinding: @escaping BindingAdmitter,
            canonicalStorage: CanonicalStorage? = nil,
            canonicalDisplayName: CanonicalDisplayNameLookup? = nil
        ) -> Self {
            .init(
                workspace: { workspace },
                workspaceWithID: { id in workspace?.id == id ? workspace : nil },
                displayName: { _ in displayName },
                isSuppressed: { isSuppressed },
                bypassesSuppression: { bypassesSuppression },
                isPreparedSavedHost: { isPreparedSavedHost },
                saveAdmission: saveAdmission,
                creationIsCurrent: creationIsCurrent,
                admitBinding: admitBinding,
                isRestoringConfiguration: { isRestoringConfiguration },
                canonicalStorage: canonicalStorage,
                canonicalDisplayName: canonicalDisplayName
            )
        }

        package func displayName(for tabID: UUID, in workspace: any AgentSessionWorkspaceTarget) -> String {
            canonicalDisplayName?(workspace, tabID) ?? displayName(tabID)
        }

        package var workspaceID: UUID? {
            canonicalStorage?.workspaceID ?? workspace()?.id
        }

        package func readWorkspace() async -> (any AgentSessionWorkspaceTarget)? {
            if let canonicalStorage { return await readWorkspace(withID: canonicalStorage.workspaceID) }
            return workspace()
        }

        package func readWorkspace(withID id: UUID) async -> (any AgentSessionWorkspaceTarget)? {
            if let canonicalStorage {
                guard id == canonicalStorage.workspaceID,
                      let workspace = await canonicalStorage.readWorkspace(id), workspace.id == id else { return nil }
                return workspace
            }
            return workspaceWithID(id)
        }
    }

    package struct Presentation {
        package typealias TabIDLookup = @AgentSessionActor () -> UUID?
        package typealias SessionPredicate = @AgentSessionActor (AgentTabSession) -> Bool
        package typealias SessionAction = @AgentSessionActor (AgentTabSession) -> Void
        package typealias CommitHandler = @AgentSessionActor (AgentTabSession, AgentSessionSaveRuntime.Receipt, Int) -> Void

        package let currentTabID: TabIDLookup
        package let isActivelyPresenting: SessionPredicate
        package let didRefreshDerivedState: SessionAction
        package let requestRefresh: SessionAction
        package let didCommit: CommitHandler

        package init(
            currentTabID: @escaping TabIDLookup,
            isActivelyPresenting: @escaping SessionPredicate,
            didRefreshDerivedState: @escaping SessionAction,
            requestRefresh: @escaping SessionAction,
            didCommit: @escaping CommitHandler
        ) {
            self.currentTabID = currentTabID
            self.isActivelyPresenting = isActivelyPresenting
            self.didRefreshDerivedState = didRefreshDerivedState
            self.requestRefresh = requestRefresh
            self.didCommit = didCommit
        }
    }

    private weak var scope: AgentSessionRuntimeStore.Scope?
    package let queue = AgentSessionSaveQueue()

    /// Until admission installs a persistent ID, only the draft object identifies this writer.
    /// Keep its waiters through the first commit so they never see a half-created binding.
    private struct FirstSave {
        var waiters: [CheckedContinuation<AgentSessionRuntimeStore.Writer?, Never>] = []
        var followUp = false
    }

    private var firstSaves: [ObjectIdentifier: FirstSave] = [:]
    package var composition: Composition?
    package var presentation: Presentation?
    package var observeRetainedVisibleDrainStorage: Any?
    package var retainDetachedFinalSaveFailure: (@AgentSessionActor (_ message: String, _ writer: AgentSessionRuntimeStore.Writer) -> Void)?
    private struct DetachedFinalSaveFailure {
        package let writer: AgentSessionRuntimeStore.WriterIdentity
        package let terminal: AgentRunTerminalCommitRevision
        package let message: String
    }

    private var detachedFinalSaveFailures: [UUID: DetachedFinalSaveFailure] = [:]

    private struct PendingName {
        weak var session: AgentTabSession?
        let name: String
    }

    /// Names a rename gave to live chats whose tab still shows the old one here.
    private var pendingNames: [UUID: PendingName] = [:]
    /// Monotonic counter incremented per session whenever `rename(_:to:)` runs.
    private var renameGenerations: [UUID: UInt64] = [:]
    package var perfRecorder: any AgentModePerfRecording = NoopAgentModePerfRecorder()
    /// Storage counts the canonical transcript. The local presentation can omit quiet replies.
    package var saver: Saver = { payload, workspace, _ in
        try await AgentSessionDataService.shared.saveAgentSession(
            payload,
            for: AgentSessionWorkspaceDescriptor(workspace),
            preparation: .alreadyCanonicalTranscript
        )
    }

    #if DEBUG
        package var test_afterConfiguredCreationAcknowledgement: (@AgentSessionActor (AgentSessionCreationHandle) async -> Void)?
    #endif

    package var debounce: Debounce = { try await Task.sleep(nanoseconds: 1_000_000_000) }
    private var sessions: [UUID: AgentTabSession] {
        scope?.sessions ?? [:]
    }

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    package func makeRunHooks() -> AgentRunPersistenceHooks {
        .init(scheduleSave: { [self] session in scheduleSave(for: session) })
    }

    private func currentOwner(for sessionID: UUID) -> AgentTabSession? {
        guard let workspaceID = composition?.workspaceID,
              case let .unique(writer) = scope?.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope === scope else { return nil }
        return writer.session
    }

    package func makeSaveCommitToken(
        for session: TabSession,
        workspace: any AgentSessionWorkspaceTarget,
        allowsNewerContent: Bool = false
    ) -> SessionSaveCommitToken? {
        guard let binding = session.persistentSessionBindingIdentity,
              binding.sessionID == session.activeAgentSessionID,
              !session.bindingTransitionInProgress
        else {
            return nil
        }
        return SessionSaveCommitToken(
            tabID: session.tabID,
            sessionIdentity: ObjectIdentifier(session),
            workspaceID: workspace.id,
            workspaceDirectoryPath: sessionSaveWorkspaceDirectoryPath(for: workspace),
            binding: binding,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: session.sourceItemsRevision,
            persistenceMutationGeneration: session.persistenceMutationGeneration,
            saveRequestGeneration: session.saveRequestGeneration,
            allowsNewerContent: allowsNewerContent
        )
    }

    private func sessionSaveWorkspaceDirectoryPath(for workspace: any AgentSessionWorkspaceTarget) -> String {
        WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: workspace, root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL.path
    }

    package func isSaveCommitTokenCurrent(
        _ token: SessionSaveCommitToken,
        requireWorkspaceMatch: Bool = true,
        creationHandle: AgentSessionCreationHandle? = nil
    ) -> Bool {
        if requireWorkspaceMatch {
            // A storage move can preserve every session/binding identity. The completed write
            // only acknowledges the placement captured from the workspace passed to its saver.
            guard let workspace = composition?.workspace(),
                  workspace.id == token.workspaceID,
                  sessionSaveWorkspaceDirectoryPath(for: workspace) == token.workspaceDirectoryPath
            else { return false }
        }
        guard let session = sessions[token.tabID] else { return false }
        return token.matches(session, creationHandle: creationHandle, beforeWrite: true)
    }

    private func requestFreshSaveForCurrentOwner(
        sessionID: UUID,
        fallbackSession: TabSession
    ) {
        let currentOwner = currentOwner(for: sessionID)
        if let currentOwner {
            currentOwner.isDirty = true
            queue.requestFollowUp(sessionID: sessionID)
        } else if fallbackSession.activeAgentSessionID == sessionID {
            fallbackSession.isDirty = true
            queue.requestFollowUp(sessionID: sessionID)
        }
    }

    private func detachedFinalSaveFailure(for session: AgentTabSession) -> DetachedFinalSaveFailure? {
        guard let failure = detachedFinalSaveFailures[session.tabID], session.isDirty, !session.runState.isActive,
              session.lastTerminalCommitRevision == failure.terminal,
              scope?.originatingWriter(identity: failure.writer, session: session) != nil
        else { return nil }
        return failure
    }

    /// A passive settlement signal may transfer a known failure, but never starts a save.
    package func retainDetachedFinalSaveFailureIfReady() {
        guard !detachedFinalSaveFailures.isEmpty, let retainDetachedFinalSaveFailure, let scope,
              scope.executableHostStorage != nil, !scope.isRetiring, scope.saveQueue.inFlightSessionIDs.isEmpty,
              scope.sessions.values.allSatisfy({ !scope.presentation.hasPresenter(for: $0) && scope.settlement(for: $0).canJoinHostDrain })
        else { return }
        for session in scope.sessions.values {
            guard let failure = detachedFinalSaveFailure(for: session),
                  let writer = scope.originatingWriter(identity: failure.writer, session: session), writer.isCurrent else { continue }
            retainDetachedFinalSaveFailure(failure.message, writer)
            return
        }
    }

    /// The one way to rename a chat that is open, from any window. Its next save writes the new
    /// name with the newest messages, even if this owner has not received the tab's change yet.
    package func rename(_ session: TabSession, to name: String) {
        guard sessions[session.tabID] === session, let sessionID = session.activeAgentSessionID,
              !session.subscriptionAccountBinding.blocksProviderOperations else { return }
        renameGenerations[sessionID, default: 0] &+= 1
        pendingNames[sessionID] = PendingName(session: session, name: name)
        // A chat with unsaved changes may refuse to load, so until its file has loaded the name only waits.
        guard session.hasLoadedPersistedState || session.restorationAdmissionFailureMessage == nil else { return }
        savePendingName(for: session)
    }

    /// Saves a name that was waiting for the chat's file to load.
    package func savePendingName(for session: TabSession) {
        guard let sessionID = session.activeAgentSessionID, pendingNames[sessionID]?.session === session,
              !session.subscriptionAccountBinding.blocksProviderOperations else { return }
        session.isDirty = true
        scheduleSave(for: session)
    }

    package func scheduleSave(for tabID: UUID) {
        guard composition?.isSuppressed() == false else { return }
        guard let session = sessions[tabID] else { return }
        if firstSaves[ObjectIdentifier(session)] != nil {
            firstSaves[ObjectIdentifier(session)]?.followUp = true
            return
        }
        guard session.creationState == nil, detachedFinalSaveFailure(for: session) == nil else { return }
        session.saveRequestGeneration &+= 1
        guard !session.isInstallingHandoffWorktreeBindings else {
            // Handoff saves the destination explicitly once its inherited bindings are installed.
            session.saveDebounceTask?.cancel()
            session.saveDebounceTask = nil
            return
        }
        #if DEBUG
            let replacedPendingSave = session.saveDebounceTask != nil
            perfRecorder.increment("save.schedule", tabID: tabID)
            if replacedPendingSave {
                perfRecorder.increment("save.schedule.replaced", tabID: tabID)
            }
            perfRecorder.event("save.schedule", tabID: tabID, fields: ["replaced": String(replacedPendingSave), "dirty": String(session.isDirty)])
        #endif
        session.saveDebounceTask?.cancel()
        // Constant agent output must not put a save off for good. Queued and returned messages wait for it.
        let deadline = session.saveDeadline ?? ContinuousClock.now + .seconds(5)
        session.saveDeadline = deadline
        let capturedScope = scope
        let binding = session.persistentSessionBindingIdentity
        let transition = session.bindingTransitionGeneration
        let requestID = UUID()
        session.saveDebounceRequestID = requestID
        session.saveDebounceTask = Task { [self, session, capturedScope] in
            defer {
                if session.saveDebounceRequestID == requestID {
                    session.saveDebounceRequestID = nil
                    session.saveDebounceTask = nil
                }
            }
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining >= .seconds(1) {
                    try await debounce()
                } else if remaining > .zero {
                    try await Task.sleep(until: deadline, clock: .continuous)
                }
            } catch { return }
            guard !Task.isCancelled, capturedScope?.sessions[tabID] === session,
                  !session.isInstallingHandoffWorktreeBindings else { return }
            session.saveDeadline = nil
            guard session.persistentSessionBindingIdentity == binding,
                  session.bindingTransitionGeneration == transition
            else {
                // Requalification of the same live object must not lose a coalesced save.
                // The new timer captures the new incarnation, but a recycled tab's different
                // object never inherits this predecessor's request. Admission still applies.
                if session.isDirty { scheduleSave(for: session) }
                return
            }
            guard detachedFinalSaveFailure(for: session) == nil else { return }
            _ = await saveSessionCore(for: tabID, kind: .periodic)
        }
    }

    /// Schedules persistence only while the supplied object is still the live
    /// owner of its tab identifier. Stale predecessors must not save successors.
    package func scheduleSave(for session: TabSession) {
        guard sessions[session.tabID] === session else { return }
        scheduleSave(for: session.tabID)
    }

    package func scheduleSaveForCommandOutput(session: TabSession, minInterval: TimeInterval = 5.0) {
        guard sessions[session.tabID] === session else { return }
        scheduleSaveForCommandOutput(tabID: session.tabID, minInterval: minInterval)
    }

    package func scheduleSaveForCommandOutput(tabID: UUID, minInterval: TimeInterval = 5.0) {
        guard let session = sessions[tabID] else { return }
        let now = Date()
        if let lastSaveAt = session.lastCommandOutputSaveAt,
           now.timeIntervalSince(lastSaveAt) < minInterval
        {
            #if DEBUG
                perfRecorder.increment("save.commandOutput.skipped", tabID: tabID)
                perfRecorder.event(
                    "save.commandOutput.skipped",
                    tabID: tabID,
                    fields: [
                        "elapsed": String(format: "%.2fs", now.timeIntervalSince(lastSaveAt)),
                        "minInterval": String(format: "%.2fs", minInterval)
                    ]
                )
            #endif
            return
        }
        session.lastCommandOutputSaveAt = now
        #if DEBUG
            perfRecorder.increment("save.commandOutput.scheduled", tabID: tabID)
            perfRecorder.event("save.commandOutput.scheduled", tabID: tabID, fields: ["minInterval": String(format: "%.2fs", minInterval)])
        #endif
        scheduleSave(for: tabID)
    }

    @discardableResult
    package func saveSession(
        for tabID: UUID, writer expectation: WriterExpectation = .currentOwner,
        operationIsCurrent: (@AgentSessionActor () async -> Bool)? = nil, observingPhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> AgentSessionSaveResult {
        switch await saveSessionCore(for: tabID, writer: expectation, operationIsCurrent: operationIsCurrent, observingPhase: observingPhase) {
        case .durablySaved:
            .saved
        case .notRequired:
            .notRequired
        case let .deferred(message):
            .deferred(message)
        case let .failed(failure):
            .failed(failure)
        }
    }

    package typealias SessionCreationSave = AgentSessionCreationSave

    package func saveSessionCore(
        for tabID: UUID, creationSave: SessionCreationSave? = nil,
        writer expectation: WriterExpectation = .currentOwner, kind: AgentSessionSaveKind = .required,
        operationIsCurrent: (@AgentSessionActor () async -> Bool)? = nil, observingPhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> AgentSessionSaveCoreResult {
        #if DEBUG
            let diagnosticsStartMS = perfRecorder.timestampMSIfEnabled()
            perfRecorder.increment("save.session.invoked", tabID: tabID)
        #endif
        guard permits(expectation, tabID: tabID) else {
            return .deferred("The originating writer changed before persistence.")
        }
        let composition = composition
        guard composition != nil else { return .deferred("The runtime persistence composition is unavailable.") }
        guard let session = sessions[tabID] else {
            #if DEBUG
                perfRecorder.event("save.session.skipped", tabID: tabID, fields: ["reason": "missing"])
            #endif
            return .notRequired
        }
        let draft = ObjectIdentifier(session)
        if firstSaves[draft] != nil {
            firstSaves[draft]?.followUp = true
            return .deferred("A save for this session is already in flight.")
        }
        // Reserve before any authority check that can suspend, including the workspace hop.
        let isFirstSave = session.activeAgentSessionID == nil
        if isFirstSave { firstSaves[draft] = FirstSave() }
        var preserveDraftRequest = false
        var committedWriter: AgentSessionRuntimeStore.Writer?
        defer {
            if isFirstSave, let pending = firstSaves.removeValue(forKey: draft) {
                for waiter in pending.waiters {
                    waiter.resume(returning: committedWriter)
                }
                if pending.followUp, committedWriter?.isCurrent == true || preserveDraftRequest {
                    scheduleSave(for: session)
                }
            }
        }
        var effectiveCreationSave = creationSave
        func synchronousAdmissionFailure() -> AgentSessionSaveCoreResult? {
            guard sessions[tabID] === session, permits(expectation, tabID: tabID) else {
                return .deferred("The originating writer changed before persistence.")
            }
            guard composition?.isSuppressed() == false || composition?.bypassesSuppression() == true else {
                return .notRequired
            }
            if composition?.isPreparedSavedHost() == true,
               let id = session.activeAgentSessionID, scope?.store.deletionStatus(id) != .live
            {
                return .deferred("The saved target is being deleted or has been deleted; its retired runtime cannot write it back.")
            }
            if scope?.appHooks.providerSwitchBlocksSave(session) == true {
                return .deferred(AgentSessionLinkSendFailure.targetBusy.rawValue)
            }
            if let refusal = composition?.saveAdmission(session) { return .deferred(refusal) }
            if let handle = effectiveCreationSave?.handle {
                guard handle.session === session, composition?.creationIsCurrent(handle) == true,
                      session.creationHandleIsCurrent(handle)
                else { return .deferred("The session creation owner changed before persistence.") }
            } else if let message = session.restorationAdmissionFailureMessage {
                return .failed(.init(operation: .save, tabID: tabID, message: message))
            }
            guard !session.isInstallingHandoffWorktreeBindings else {
                return .deferred("Handoff is still preparing this chat's worktree execution location.")
            }
            return nil
        }
        func operationStillCurrent() async -> Bool {
            if let operationIsCurrent {
                return await operationIsCurrent()
            }
            return true
        }
        /// The canonical read can suspend. Reuse the save owner's admission rules at each
        /// storage boundary; these are not fresh command admission or cleanup authority.
        func admissionFailure() async -> AgentSessionSaveCoreResult? {
            if let failure = synchronousAdmissionFailure() { return failure }
            if let operationIsCurrent {
                guard await operationIsCurrent() else {
                    return .deferred("The originating writer changed before persistence.")
                }
                if let failure = synchronousAdmissionFailure() { return failure }
            }
            return nil
        }
        if let failure = await admissionFailure() { return failure }
        guard session.isDirty || session.activeAgentSessionID == nil else {
            #if DEBUG
                perfRecorder.event("save.session.skipped", tabID: tabID, fields: ["reason": "clean"])
            #endif
            return .notRequired
        }
        let hasConversationContent = !session.items.isEmpty || !session.transcript.turns.isEmpty || session.runState.isActive || session.hasPendingQuestionUI || session.pendingApproval != nil || session.hasPendingCodexHookReviewWait || session.pendingPermissionsRequest != nil || session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil || session.worktreeMergeOperations.contains { $0.status.isActive }
        if session.activeAgentSessionID == nil, !hasConversationContent {
            return .notRequired
        }
        let originalToken = session.currentRestorationBindingToken
        let draftOwner = isFirstSave ? scope?.membership(of: session) : nil
        let draftWorkspace = isFirstSave ? composition?.workspaceID : nil
        guard let admission = await composition?.admitBinding(session) else {
            // Preserve only an independent request made during the hop, never retry this failure.
            preserveDraftRequest = draftOwner?.permitsBindingPreparation == true
                && draftWorkspace != nil && self.composition?.workspaceID == draftWorkspace
                && session.activeAgentSessionID == nil && session.isDirty
                && !session.bindingTransitionInProgress && session.restorationAdmissionFailureMessage == nil
            return .failed(.init(operation: .save, tabID: tabID, message: "A required session binding could not be established."))
        }
        let sessionID = admission.sessionID
        if let creation = admission.creation { effectiveCreationSave = .configured(creation) }
        defer {
            // Only a handle minted by this save can be left preparing by an early return.
            // The payload writer moves it to ready before writing, making this a no-op then.
            if let creation = admission.creation {
                session.failCreationPreparation(creation, message: "Initial session persistence was interrupted before configuration.")
            }
        }
        guard session.activeAgentSessionID == sessionID,
              originalToken == nil || session.currentRestorationBindingToken == originalToken
        else {
            return .deferred("The originating writer changed before persistence.")
        }
        if let failure = synchronousAdmissionFailure() { return failure }
        session.saveRequestGeneration &+= 1
        let saveQueue = queue
        guard saveQueue.begin(sessionID: sessionID) else {
            return .deferred("A save for this session is already in flight.")
        }
        let creationOwnerID = effectiveCreationSave?.handle.ownerID
        if let creationOwnerID { session.activeCreationSaveOwnerID = creationOwnerID }
        defer {
            if let creationOwnerID, session.activeCreationSaveOwnerID == creationOwnerID {
                session.activeCreationSaveOwnerID = nil
            }
            defer { scope?.noteSettlementChanged() }
            if saveQueue.finish(sessionID: sessionID) {
                if let currentOwner = currentOwner(for: sessionID) {
                    scheduleSave(for: currentOwner.tabID)
                } else if sessions[tabID] === session,
                          session.activeAgentSessionID == sessionID
                {
                    scheduleSave(for: tabID)
                }
            }
        }
        // Reserve the admitted session's queue before reading its workspace or preparing content.
        guard let membership = scope?.membership(of: session) else {
            return .deferred("The originating writer changed before persistence.")
        }
        // A periodic save of a running chat never builds here. Constant output makes the transcript
        // old again at once, so it takes the last background result and leaves the rest for the next save.
        typealias Refresh = AgentSessionTranscriptRefreshRuntime
        var refreshesInBackground = kind == .periodic && effectiveCreationSave == nil && session.runState.isActive
        for _ in 0 ..< 2 where refreshesInBackground && !Refresh.isDerivedTranscriptCurrent(for: session) {
            guard let refresh = scope?.observation.backgroundRefresh(for: session) else {
                refreshesInBackground = false
                break
            }
            await refresh.value
        }
        let initialWorkspace = await composition?.readWorkspace()
        guard membership.isCurrent else {
            return .deferred("The originating writer changed before persistence.")
        }
        if let failure = await admissionFailure() { return failure }
        guard membership.isCurrent else {
            return .deferred("The originating writer changed before persistence.")
        }
        guard var workspace = initialWorkspace else {
            return .failed(.init(operation: .save, tabID: tabID, message: "Active workspace is unavailable."))
        }
        let leavesNewerOutput = refreshesInBackground && session.runState.isActive
            && !session.nextSaveMustBeComplete && !Refresh.isDerivedTranscriptCurrent(for: session)
        if leavesNewerOutput, session.pendingSourceItemsMutationSummary?.allowsIncrementalFinalTurnRebuild != true {
            // More than new output is missing. A message that has just left the queue, for example,
            // would be in neither the queue nor the transcript.
            session.nextSaveMustBeComplete = true
            saveQueue.requestFollowUp(sessionID: sessionID)
            return .deferred("The transcript is still being updated in the background.")
        }
        session.nextSaveMustBeComplete = false
        let allowsNewerContent = effectiveCreationSave == nil
            && (kind == .quitting || kind == .periodic && session.runState.isActive)

        func displayName(in workspace: any AgentSessionWorkspaceTarget) -> String {
            if let pending = session.unpublishedCarrier, pending.ownerID == creationOwnerID {
                return composition?.canonicalDisplayName?(workspace, tabID)
                    ?? AgentSessionRestoreSupport.normalizedSessionTitle(pending.displayName)
            }
            let tabName = composition?.displayName(for: tabID, in: workspace) ?? AgentSessionRestoreSupport.normalizedSessionTitle(nil)
            // A first save is only valid for the name it was prepared with, so a rename waits for the next one.
            guard effectiveCreationSave == nil, let pending = pendingNames[sessionID], pending.session === session else { return tabName }
            if tabName == pending.name { pendingNames[sessionID] = nil }
            return pending.name
        }

        /// Re-validates writer, binding, admission, display name, and unchanged storage placement
        /// before retrying a required save superseded strictly by concurrent content mutations on
        /// the same session.
        func retryWorkspaceAfterContentSupersession(
            for token: SessionSaveCommitToken,
            writer: AgentSessionRuntimeStore.Writer,
            sessionName: String,
            renameGeneration: UInt64
        ) async -> (any AgentSessionWorkspaceTarget)? {
            guard !Task.isCancelled, membership.isCurrent, await admissionFailure() == nil,
                  !Task.isCancelled, membership.isCurrent,
                  writer.isCurrent, session.isDirty,
                  renameGenerations[sessionID] ?? 0 == renameGeneration,
                  token.matchesIdentity(session, creationHandle: effectiveCreationSave?.handle),
                  session.sourceItemsRevision != token.sourceItemsRevision
                  || session.persistenceMutationGeneration != token.persistenceMutationGeneration
            else { return nil }
            guard let refreshed = await composition?.readWorkspace(withID: token.workspaceID),
                  refreshed.id == token.workspaceID,
                  sessionSaveWorkspaceDirectoryPath(for: refreshed) == token.workspaceDirectoryPath,
                  displayName(in: refreshed) == sessionName
            else { return nil }
            if composition?.canonicalStorage == nil {
                guard let currentWorkspace = composition?.workspace(),
                      currentWorkspace.id == token.workspaceID,
                      sessionSaveWorkspaceDirectoryPath(for: currentWorkspace) == token.workspaceDirectoryPath,
                      displayName(in: currentWorkspace) == sessionName
                else { return nil }
            }
            guard !Task.isCancelled, membership.isCurrent, await admissionFailure() == nil,
                  !Task.isCancelled, membership.isCurrent,
                  writer.isCurrent, session.isDirty,
                  renameGenerations[sessionID] ?? 0 == renameGeneration,
                  token.matchesIdentity(session, creationHandle: effectiveCreationSave?.handle)
            else { return nil }
            return refreshed
        }

        // Keep phase evidence strictly monotonic across content-supersession retries so a retry
        // never downgrades `.writeReturned` back to `.writeMayHaveCommitted` or emits duplicates.
        var highestObservedWriteRank = 0
        let forwardPhase: AgentSessionPayloadWriter.PhaseObserver? = observingPhase.map { observer in
            { phase in
                let rank = switch phase {
                case .beforeWrite: 0
                case .writeMayHaveCommitted: 1
                case .writeReturned: 2
                case .durablySaved: 3
                }
                guard rank > highestObservedWriteRank else { return }
                highestObservedWriteRank = rank
                observer(phase)
            }
        }

        let canRetryContent = switch effectiveCreationSave {
        case nil: true
        case let .configured(handle): handle.expectedConfigurationStamp == nil
        case .recovery: false
        }
        var supersededCreation: AgentSessionSaveRuntime.PreparedWrite?
        let maxContentSupersessionRetries = 3
        for attempt in 0 ... maxContentSupersessionRetries {
            if attempt > 0 {
                session.saveRequestGeneration &+= 1
            }
            let targetWorkspace = workspace
            let isActiveOwnedForSave = presentation?.isActivelyPresenting(session) == true
            let preparation = AgentSessionTranscriptRefreshRuntime.prepareSave(
                for: session, isActiveOwnedForSave: isActiveOwnedForSave, leavesNewerOutput: leavesNewerOutput,
                perfRecorder: perfRecorder, diagnosticPresentationID: perfRecorder.shortID(presentation?.currentTabID()),
                didRefreshDerivedState: { [self] session in
                    presentation?.didRefreshDerivedState(session)
                    scope?.presentation.transcriptSnapshotChanged(session)
                }
            )
            let persistableSnapshot = preparation.snapshot
            let shouldRefreshAfterPreparation = preparation.shouldRefreshPresentation
            if shouldRefreshAfterPreparation {
                // Only refresh sessions that can publish active bindings now. Inactive
                // persistence-only saves must not feed back into UI projection work.
                if isActiveOwnedForSave {
                    #if DEBUG
                        perfRecorder.increment("save.session.innerRefresh", tabID: tabID)
                        perfRecorder.event("save.session.innerRefresh", tabID: tabID)
                    #endif
                    presentation?.requestRefresh(session)
                } else {
                    #if DEBUG
                        perfRecorder.increment("save.session.innerRefreshSkippedInactive", tabID: tabID)
                        perfRecorder.event(
                            "save.session.innerRefreshSkipped",
                            tabID: tabID,
                            fields: [
                                "reason": "inactiveTab",
                                "currentTabID": perfRecorder.shortID(presentation?.currentTabID())
                            ]
                        )
                    #endif
                }
            }

            // Build the persisted session only for the binding generation captured below.
            let renameGeneration = renameGenerations[sessionID] ?? 0
            let sessionName = displayName(in: targetWorkspace)
            var lastValidatedWorkspace = targetWorkspace
            let agentSession = AgentSessionPayloadBuilder.makePayload(
                session: session, sessionID: sessionID, workspaceID: targetWorkspace.id,
                name: sessionName, snapshot: persistableSnapshot
            )
            let canonicalItemCount = agentSession.itemCount ?? persistableSnapshot.canonicalVisibleRowCount
            guard let saveToken = makeSaveCommitToken(for: session, workspace: targetWorkspace, allowsNewerContent: allowsNewerContent),
                  isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: composition?.canonicalStorage == nil, creationHandle: effectiveCreationSave?.handle)
            else {
                if await operationStillCurrent(), permits(expectation, tabID: tabID) {
                    requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
                }
                return .deferred("The session or its storage location changed before persistence could commit.")
            }

            guard case let .unique(writer) = scope?.resolveWriter(
                workspaceID: targetWorkspace.id, sessionID: sessionID
            ), writer.session === session else {
                // Unknown placement and conflicting identities are not transient save retries.
                // Keep dirty state and fail required flushes honestly; do not guess a workspace,
                // bypass writer admission, or spin a debounce loop while the conflict remains.
                return .deferred("The session does not have a unique runtime writer for this workspace.")
            }
            if case let .exact(expected) = expectation {
                guard expected.identity == writer.identity, expected.session === writer.session,
                      permits(expectation, tabID: tabID)
                else {
                    return .deferred("The originating writer changed before persistence could commit.")
                }
            }
            let terminalAtSave = session.runState.isActive ? nil : session.lastTerminalCommitRevision
            let preparedWrite: AgentSessionSaveRuntime.PreparedWrite
            do {
                preparedWrite = try AgentSessionSaveRuntime.prepare(
                    payload: agentSession, session: session, creation: effectiveCreationSave,
                    leavesNewerOutput: leavesNewerOutput, superseding: supersededCreation
                )
            } catch {
                return .failed(.init(operation: .save, tabID: tabID, message: error.localizedDescription))
            }
            do {
                let outcome = try await AgentSessionSaveRuntime.commit(
                    preparedWrite,
                    workspace: targetWorkspace,
                    canonicalItemCount: canonicalItemCount,
                    writer: writer,
                    token: saveToken,
                    storageIsCurrent: { [self] in
                        guard let current = await composition?.readWorkspace(withID: targetWorkspace.id),
                              current.id == targetWorkspace.id, await admissionFailure() == nil,
                              isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: composition?.canonicalStorage == nil, creationHandle: effectiveCreationSave?.handle)
                        else { return false }
                        guard WorkspaceSessionSidecarMigration.workspaceDirectory(
                            for: current, root: AgentSessionDataService.defaultWorkspaceRootURL()
                        ).standardizedFileURL.path == saveToken.workspaceDirectoryPath,
                            composition?.canonicalDisplayName == nil || displayName(in: current) == sessionName
                        else { return false }
                        lastValidatedWorkspace = current
                        return true
                    },
                    currentName: { displayName(in: lastValidatedWorkspace) },
                    observingPhase: forwardPhase,
                    saver: saver
                )
                let receipt: AgentSessionSaveRuntime.Receipt
                switch outcome {
                case let .deferred(message, requestFreshSave):
                    if kind == .required, canRetryContent,
                       requestFreshSave, attempt < maxContentSupersessionRetries,
                       let refreshedWorkspace = await retryWorkspaceAfterContentSupersession(
                           for: saveToken,
                           writer: writer,
                           sessionName: sessionName,
                           renameGeneration: renameGeneration
                       )
                    {
                        if case .configured = effectiveCreationSave { supersededCreation = preparedWrite }
                        workspace = refreshedWorkspace
                        continue
                    }
                    // A stale exact operation cannot dirty or request a retry through its successor.
                    // Independently queued owner saves still drain through the existing queue defer.
                    if requestFreshSave, await operationStillCurrent(), permits(expectation, tabID: tabID) {
                        requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
                    }
                    return .deferred(message)
                case let .committed(committed):
                    receipt = committed
                }
                guard permits(expectation, tabID: tabID) else {
                    return .deferred("The originating writer changed after persistence committed.")
                }
                if let presentation {
                    presentation.didCommit(session, receipt, canonicalItemCount)
                } else {
                    scope?.presentation.sessionSaveCommitted(session, receipt: receipt, canonicalItemCount: canonicalItemCount)
                }
                #if DEBUG
                    if let diagnosticsStartMS {
                        perfRecorder.event(
                            "save.session.complete",
                            tabID: tabID,
                            fields: [
                                "duration": perfRecorder.formatElapsedMS(since: diagnosticsStartMS),
                                "itemCount": String(canonicalItemCount)
                            ]
                        )
                    }
                #endif
                let durableBindingToken = receipt.binding
                guard permits(expectation, tabID: tabID), session.currentRestorationBindingToken == durableBindingToken else {
                    if await operationStillCurrent(), permits(expectation, tabID: tabID) {
                        requestFreshSaveForCurrentOwner(sessionID: sessionID, fallbackSession: session)
                    }
                    return .deferred("The session binding changed after persistence committed.")
                }
                writer.scope.store.publishIndexCommit(receipt, writer: writer, count: canonicalItemCount)
                writer.scope.drafts.chatSaved(receipt.payload, for: session)
                detachedFinalSaveFailures.removeValue(forKey: tabID)
                if leavesNewerOutput {
                    saveQueue.requestFollowUp(sessionID: sessionID)
                    return .deferred("The next save writes the newest output.")
                }
                committedWriter = writer
                forwardPhase?(.durablySaved(durableBindingToken))
                return .durablySaved(durableBindingToken)
            } catch {
                #if DEBUG
                    perfRecorder.event("save.session.error", tabID: tabID, fields: ["error": String(describing: error)])
                #endif
                let failure = AgentSessionPersistenceFailure(
                    operation: .save,
                    tabID: tabID,
                    message: String(describing: error)
                )
                print("[AgentSessionPersistenceRuntime] Failed to save session: \(failure.message)")
                if retainDetachedFinalSaveFailure != nil, !Task.isCancelled, writer.isCurrent, let scope,
                   !scope.isRetiring, !scope.presentation.hasPresenter(for: session),
                   let terminal = terminalAtSave, session.lastTerminalCommitRevision == terminal, !session.runState.isActive,
                   isSaveCommitTokenCurrent(saveToken, requireWorkspaceMatch: false, creationHandle: effectiveCreationSave?.handle)
                {
                    detachedFinalSaveFailures[tabID] = .init(writer: writer.identity, terminal: terminal, message: failure.message)
                }
                return .failed(failure)
            }
        }
        return .deferred("The session changed repeatedly while persistence was committing.")
    }

    package func waitForInFlightSave(sessionID: UUID) async {
        await queue.waitForInFlightSave(sessionID: sessionID)
    }

    package func flushSave(for tabID: UUID) async {
        guard let session = sessions[tabID] else { return }
        if firstSaves[ObjectIdentifier(session)] == nil { session.saveDebounceTask?.cancel() }
        _ = await saveSession(for: tabID)
    }

    /// Quit only. A chat's drain saves after its provider has exited, so a provider that hangs
    /// would lose the chat's last messages. Write what each chat has without waiting for that.
    package func finishSavesForQuit() async {
        let saves = sessions.values.compactMap { session -> Task<Void, Never>? in
            let draft = ObjectIdentifier(session)
            let initialID = session.activeAgentSessionID
            guard initialID != nil || session.isDirty || firstSaves[draft] != nil else { return nil }
            return Task { [self] in
                // One more attempt if the first was put off or newer output arrived while it wrote.
                for _ in 0 ..< 2 {
                    // The initial write owns the debounce task even before it has a file ID.
                    if firstSaves[draft] != nil {
                        let writer = await withCheckedContinuation { firstSaves[draft]?.waiters.append($0) }
                        guard writer?.isCurrent == true else { return }
                    }
                    if let initialID, session.activeAgentSessionID != initialID { return }
                    if let sessionID = session.activeAgentSessionID {
                        while queue.inFlightSessionIDs.contains(sessionID) {
                            await waitForInFlightSave(sessionID: sessionID)
                        }
                        guard session.activeAgentSessionID == sessionID, scope?.store.deletionStatus(sessionID) == .live else { return }
                    }
                    guard session.isDirty, sessions[session.tabID] === session else { return }
                    session.saveDebounceTask?.cancel()
                    guard case .deferred = await saveSessionCore(for: session.tabID, kind: .quitting) else { return }
                }
            }
        }
        for save in saves {
            await save.value
        }
    }

    /// Internal rather than private because the cross-session send transaction uses required
    /// persistence as its delivery linearization point: the attributed row must be durable before a
    /// provider turn starts, and a debounced `scheduleSave` cannot provide that guarantee.
    package func flushSaveRequired(
        writer: AgentSessionRuntimeStore.Writer,
        observingSavePhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        await flushSaveRequired(
            for: writer.binding.tabID, workspaceID: writer.identity.workspaceID,
            writer: .exact(writer), observingSavePhase: observingSavePhase
        )
    }

    /// Bound tab ingress must capture its writer before callbacks or queue suspension.
    /// Missing and unbound tabs retain their existing no-obligation/creation policy until
    /// those callers move to explicit classification and binding admission.
    private func requiredSaveExpectation(
        _ requested: WriterExpectation, tabID: UUID, workspaceID: UUID
    ) -> WriterExpectation? {
        guard case .currentOwner = requested, let session = sessions[tabID],
              let sessionID = session.activeAgentSessionID else { return requested }
        guard let scope,
              case let .unique(writer) = scope.resolveWriter(workspaceID: workspaceID, sessionID: sessionID),
              writer.scope === scope, writer.session === session else { return nil }
        return .exact(writer)
    }

    /// Removal may discard a clean local projection without asking an unowned writer to
    /// acknowledge durability. This is not a save result and must be rechecked after awaits.
    package func canRemoveWithoutRequiredSave(for tabID: UUID, workspaceID: UUID) -> Bool {
        guard let session = sessions[tabID], let sessionID = session.activeAgentSessionID,
              !session.isDirty, session.saveDebounceTask == nil, session.saveDebounceRequestID == nil,
              session.creationState == nil, !session.bindingTransitionInProgress,
              !session.isInstallingHandoffWorktreeBindings, session.persistedLoadTask == nil,
              requiredSaveExpectation(.currentOwner, tabID: tabID, workspaceID: workspaceID) == nil
        else { return false }
        return !queue.hasPendingSave(sessionID: sessionID)
    }

    package func flushSaveRequired(
        for tabID: UUID,
        workspaceID: UUID,
        writer requestedExpectation: WriterExpectation = .currentOwner,
        admissionIsCurrent: (() -> Bool)? = nil, operationIsCurrent: (@AgentSessionActor () async -> Bool)? = nil,
        observingSavePhase: ((RequiredSavePhase) -> Void)? = nil
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        guard admissionIsCurrent?() != false else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The target binding changed before required persistence."))
        }
        if let operationIsCurrent {
            guard await operationIsCurrent(), admissionIsCurrent?() != false else {
                return .failure(.init(operation: .save, tabID: tabID, message: "The target binding changed before required persistence."))
            }
        }
        if let draft = sessions[tabID].map(ObjectIdentifier.init), firstSaves[draft] != nil {
            // Deadline-scoped removal must not wait on an unbounded writer.
            guard operationIsCurrent == nil else {
                return .failure(.init(operation: .save, tabID: tabID, message: "A save for this session is already in flight."))
            }
            let writer = await withCheckedContinuation { firstSaves[draft]?.waiters.append($0) }
            guard let writer, writer.isCurrent, writer.identity.workspaceID == workspaceID, admissionIsCurrent?() != false else {
                return .failure(.init(operation: .save, tabID: tabID, message: "The first save did not establish the originating writer."))
            }
        }
        let entrySession = sessions[tabID]
        let entryExpectation = requiredSaveExpectation(requestedExpectation, tabID: tabID, workspaceID: workspaceID)
        observingSavePhase?(.beforeWrite)
        guard let retainedScope = scope, composition != nil else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The runtime persistence owner is unavailable."))
        }
        defer { withExtendedLifetime(retainedScope) {} }
        guard let expectation = entryExpectation else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The session does not have a unique runtime writer for this workspace."))
        }
        if case .currentOwner = expectation {
            guard sessions[tabID] === entrySession, entrySession?.activeAgentSessionID == nil else {
                return .failure(.init(operation: .save, tabID: tabID, message: "The session binding changed before required persistence."))
            }
        }
        guard permits(expectation, tabID: tabID) else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The originating writer changed before required persistence."))
        }
        guard let capturedSession = sessions[tabID] else { return .success(()) }
        let capturedBinding = capturedSession.persistentSessionBindingIdentity
        let capturedRestorationToken = capturedSession.currentRestorationBindingToken
        if let message = capturedSession.restorationAdmissionFailureMessage {
            return .failure(.init(operation: .save, tabID: tabID, message: message))
        }
        if case .currentOwner = expectation { capturedSession.saveDebounceTask?.cancel() }

        if let sessionID = capturedSession.activeAgentSessionID {
            while queue.inFlightSessionIDs.contains(sessionID) {
                // Deadline-scoped removal must not join another writer's unbounded drain.
                guard operationIsCurrent == nil else {
                    return .failure(.init(operation: .save, tabID: tabID, message: "A save for this session is already in flight."))
                }
                await waitForInFlightSave(sessionID: sessionID)
            }
        }

        guard composition?.workspaceID == workspaceID else {
            return .failure(.init(
                operation: .save,
                tabID: tabID,
                message: "The owning workspace changed during required persistence."
            ))
        }
        guard permits(expectation, tabID: tabID), sessions[tabID] === capturedSession,
              capturedSession.persistentSessionBindingIdentity == capturedBinding,
              capturedSession.currentRestorationBindingToken == capturedRestorationToken,
              capturedSession.restorationAdmissionFailureMessage == nil
        else {
            return .failure(.init(
                operation: .save,
                tabID: tabID,
                message: "The live session owner changed during required persistence."
            ))
        }

        // Archive admission can expire while the writer is still current. Leave the
        // independent debounce alone rather than inheriting its save obligation.
        if case let .exact(writer) = expectation, operationIsCurrent == nil {
            return await withPreservedOwnerDebounce(for: capturedSession, writer: writer) {
                await finishRequiredSave(for: tabID, session: capturedSession, writer: expectation, operationIsCurrent: operationIsCurrent, observingSavePhase: observingSavePhase)
            }
        }
        return await finishRequiredSave(for: tabID, session: capturedSession, writer: expectation, operationIsCurrent: operationIsCurrent, observingSavePhase: observingSavePhase)
    }

    /// Call after the in-flight wait and exact-owner guard, without suspending before the
    /// operation reaches saveSessionCore's queue admission. Preserve an independently pending
    /// ordinary save, never invent a retry on behalf of a stale exact operation.
    private func withPreservedOwnerDebounce<Value>(
        for session: TabSession, writer: AgentSessionRuntimeStore.Writer,
        operation: @AgentSessionActor () async -> Value
    ) async -> Value {
        let binding = session.persistentSessionBindingIdentity
        let hadPendingDebounce = session.saveDebounceRequestID != nil
            && session.saveDebounceTask?.isCancelled == false
        session.saveDebounceTask?.cancel()
        session.saveDebounceTask = nil
        session.saveDebounceRequestID = nil
        defer {
            if hadPendingDebounce, !permits(.exact(writer), tabID: session.tabID),
               sessions[session.tabID] === session, session.persistentSessionBindingIdentity == binding,
               session.isDirty, session.saveDebounceRequestID == nil
            {
                scheduleSave(for: session)
            }
        }
        return await operation()
    }

    /// Receipt-based ingress captures the writer synchronously; all awaited work retains it.
    /// A creation handle is not permission to resolve a different writer after queueing.
    package func commitConfiguredCreation(_ handle: AgentSessionCreationHandle) async -> AgentSessionSaveCoreResult {
        guard let scope,
              case let .unique(writer) = scope.resolveWriter(
                  workspaceID: handle.workspaceID, sessionID: handle.bindingToken.bindingIdentity.sessionID
              ), writer.scope === scope
        else {
            return .deferred("The session does not have a unique runtime writer for this workspace.")
        }
        return await commitConfiguredCreation(handle, writer: writer)
    }

    package func commitConfiguredCreation(
        _ handle: AgentSessionCreationHandle, writer: AgentSessionRuntimeStore.Writer
    ) async -> AgentSessionSaveCoreResult {
        let session = handle.session
        guard writer.session === session, writer.restoration == handle.bindingToken,
              writer.identity.workspaceID == handle.workspaceID,
              permits(.exact(writer), tabID: session.tabID), composition?.creationIsCurrent(handle) == true
        else { return .deferred("The session creation owner changed.") }
        if session.hasConfiguredCreationReceipt(handle) {
            return .durablySaved(handle.bindingToken)
        }
        guard !Task.isCancelled, session.creationHandleIsCurrent(handle) else {
            session.failCreationPreparation(handle, message: "Initial session creation was cancelled or replaced.")
            return .deferred("Initial session creation was cancelled or replaced.")
        }
        while queue.inFlightSessionIDs.contains(writer.identity.sessionID) {
            await waitForInFlightSave(sessionID: writer.identity.sessionID)
            guard !Task.isCancelled, permits(.exact(writer), tabID: session.tabID),
                  composition?.creationIsCurrent(handle) == true
            else { return .deferred("Initial session creation changed while an earlier save completed.") }
            if session.hasConfiguredCreationReceipt(handle) {
                return .durablySaved(handle.bindingToken)
            }
            guard session.creationHandleIsCurrent(handle) else {
                return .deferred("Initial session creation changed while an earlier save completed.")
            }
        }
        guard permits(.exact(writer), tabID: session.tabID),
              session.currentRestorationBindingToken == handle.bindingToken,
              composition?.creationIsCurrent(handle) == true
        else { return .deferred("The originating writer changed before persistence.") }
        let result = await withPreservedOwnerDebounce(for: session, writer: writer) {
            session.isDirty = true
            return await saveSessionCore(for: session.tabID, creationSave: .configured(handle), writer: .exact(writer))
        }
        guard case let .durablySaved(token) = result else { return result }
        guard token == handle.bindingToken, permits(.exact(writer), tabID: session.tabID),
              composition?.creationIsCurrent(handle) == true, session.hasConfiguredCreationReceipt(handle)
        else { return .deferred("The session creation owner changed after persistence.") }
        #if DEBUG
            await test_afterConfiguredCreationAcknowledgement?(handle)
        #endif
        // Cancellation alone after acknowledgement does not erase the persistence fact. Loss of
        // the exact writer still refuses this operation, even if the same object reacquires it.
        guard permits(.exact(writer), tabID: session.tabID), composition?.creationIsCurrent(handle) == true,
              session.hasConfiguredCreationReceipt(handle)
        else { return .deferred("The saved session was replaced before completion.") }
        return .durablySaved(token)
    }

    private func finishRequiredSave(
        for tabID: UUID, session capturedSession: TabSession, writer expectation: WriterExpectation,
        operationIsCurrent: (@AgentSessionActor () async -> Bool)?, observingSavePhase: ((RequiredSavePhase) -> Void)?
    ) async -> Result<Void, AgentSessionPersistenceFailure> {
        let result = await saveSession(for: tabID, writer: expectation, operationIsCurrent: operationIsCurrent, observingPhase: observingSavePhase)
        guard permits(expectation, tabID: tabID) else {
            return .failure(.init(operation: .save, tabID: tabID, message: "The originating writer changed during required persistence."))
        }
        switch result {
        case .saved:
            guard !capturedSession.isDirty else {
                return .failure(.init(
                    operation: .save,
                    tabID: tabID,
                    message: "The session changed while required persistence was committing."
                ))
            }
            return .success(())
        case .notRequired:
            // Suppression can skip a dirty save. An exact-writer caller requires an
            // acknowledgment, not merely the absence of an attempted write. Remaining
            // unbound/missing tab ingress keeps its legacy notRequired behavior until callers
            // classify no-persistence obligations and binding admission explicitly.
            if case .exact = expectation {
                guard !capturedSession.isDirty,
                      capturedSession.qualifiedRestorationReadiness.isAuthoritative,
                      capturedSession.restorationAdmissionFailureMessage == nil
                else {
                    return .failure(.init(
                        operation: .save,
                        tabID: tabID,
                        message: "Required persistence was skipped without a clean, restored session."
                    ))
                }
            }
            return .success(())
        case let .deferred(message):
            return .failure(.init(operation: .save, tabID: tabID, message: message))
        case let .failed(failure):
            return .failure(failure)
        }
    }
}
