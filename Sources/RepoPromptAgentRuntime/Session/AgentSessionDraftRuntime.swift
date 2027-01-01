import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime
import RepoPromptShared

/// User work belongs to the runtime, not the lifetime of its composer. The existing
/// fragment ledger remains the one acknowledgement authority; presentation only observes.
@AgentSessionActor
package final class AgentSessionDraftRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    /// Input of a tab that has no session, or whose chat is being deleted.
    package var pendingTabDrafts: [UUID: AgentQueuedDraft] = [:] {
        didSet {
            for tabID in Set(oldValue.keys).union(pendingTabDrafts.keys) {
                if tabID != writingDraftTabID { refreshCachedDraft(tabID) }
            }
        }
    }

    package var ledger = AgentComposerDraftRestorationLedger() {
        didSet {
            for tabID in Set(oldValue.tabs.keys).union(ledger.tabs.keys) where tabID != writingDraftTabID {
                let old = oldValue.tabs[tabID]
                let new = ledger.tabs[tabID]
                if old?.storedDraftSequence != new?.storedDraftSequence || old?.replacementSequence != new?.replacementSequence {
                    refreshCachedDraft(tabID)
                }
            }
        }
    }

    package struct DraftSnapshotPayload: Equatable {
        package let text: String
        package let restorationSequence: UInt64

        package init(text: String, restorationSequence: UInt64) {
            self.text = text
            self.restorationSequence = restorationSequence
        }
    }

    package struct CachedDraftState: Equatable {
        package let snapshot: DraftSnapshotPayload
        package let composerTextVersion: UInt64
        package let replacementSequence: UInt64
        package let pendingAttachments: [AgentFileAttachment]
        package let pendingTaggedFiles: [AgentTaggedFileAttachment]

        package init(
            snapshot: DraftSnapshotPayload,
            composerTextVersion: UInt64,
            replacementSequence: UInt64,
            pendingAttachments: [AgentFileAttachment],
            pendingTaggedFiles: [AgentTaggedFileAttachment]
        ) {
            self.snapshot = snapshot
            self.composerTextVersion = composerTextVersion
            self.replacementSequence = replacementSequence
            self.pendingAttachments = pendingAttachments
            self.pendingTaggedFiles = pendingTaggedFiles
        }

        fileprivate static let empty = Self(
            snapshot: .init(text: "", restorationSequence: 0), composerTextVersion: 0, replacementSequence: 0,
            pendingAttachments: [], pendingTaggedFiles: []
        )
    }

    /// Why text came back while no window was attached to its chat. The next workspace switch that ends in this chat
    /// takes it. It goes with the text, and saved text that is only loaded has none.
    package var missedReturnMessages: [UUID: String] = [:]

    private var writingDraftTabID: UUID?
    private nonisolated let draftCache = OSAllocatedUnfairLock(initialState: [UUID: CachedDraftState]())

    private func refreshCachedDraft(_ tabID: UUID) {
        let pending = pendingTabDrafts[tabID]
        let session = draftOwner(tabID)
        let state = CachedDraftState(
            snapshot: .init(text: pending?.text ?? session?.draftText ?? "", restorationSequence: ledger.tabs[tabID]?.storedDraftSequence ?? 0),
            composerTextVersion: composerTextVersion(for: tabID),
            replacementSequence: ledger.tabs[tabID]?.replacementSequence ?? 0,
            pendingAttachments: pending?.attachments ?? session?.pendingFileAttachments ?? [],
            pendingTaggedFiles: pending?.tags ?? session?.pendingTaggedFileAttachments ?? []
        )
        draftCache.withLock { $0[tabID] = state == .empty ? nil : state }
    }

    package nonisolated func cachedDraftState(for tabID: UUID) -> CachedDraftState {
        draftCache.withLock { $0[tabID] ?? .empty }
    }

    package nonisolated func cachedText(for tabID: UUID) -> String {
        cachedDraftState(for: tabID).snapshot.text
    }

    package nonisolated func cachedComposerTextVersion(for tabID: UUID) -> UInt64 {
        cachedDraftState(for: tabID).composerTextVersion
    }

    package nonisolated func cachedReplacementSequence(for tabID: UUID) -> UInt64 {
        cachedDraftState(for: tabID).replacementSequence
    }

    package nonisolated func cachedDraftSnapshot(for tabID: UUID) -> DraftSnapshotPayload {
        cachedDraftState(for: tabID).snapshot
    }

    package nonisolated func cachedPendingAttachments(for tabID: UUID) -> [AgentFileAttachment] {
        cachedDraftState(for: tabID).pendingAttachments
    }

    package nonisolated func cachedPendingTaggedFiles(for tabID: UUID) -> [AgentTaggedFileAttachment] {
        cachedDraftState(for: tabID).pendingTaggedFiles
    }

    package enum RestorationStrategyPayload {
        case replaceIfEmpty, prependAlways, replaceAlways

        package init(_ strategy: AgentDraftRestorationStrategy) {
            switch strategy {
            case .replaceIfEmpty: self = .replaceIfEmpty
            case .prependAlways: self = .prependAlways
            case .replaceAlways: self = .replaceAlways
            }
        }

        package var strategy: AgentDraftRestorationStrategy {
            switch self {
            case .replaceIfEmpty: .replaceIfEmpty
            case .prependAlways: .prependAlways
            case .replaceAlways: .replaceAlways
            }
        }
    }

    package struct RestorationOperationPayload {
        private struct Fragment {
            let sequence: UInt64
            let text: String
        }

        private let rejectedDraftText: String
        private let draftTextBeforeRestoration: String
        private let composedDraftText: String
        private let fragments: [Fragment]

        package init(_ operation: AgentComposerDraftRestorationOperation) {
            rejectedDraftText = operation.rejectedDraftText
            draftTextBeforeRestoration = operation.draftTextBeforeRestoration
            composedDraftText = operation.composedDraftText
            fragments = operation.fragments.map { .init(sequence: $0.sequence, text: $0.text) }
        }

        package var operation: AgentComposerDraftRestorationOperation {
            .init(
                rejectedDraftText: rejectedDraftText, draftTextBeforeRestoration: draftTextBeforeRestoration,
                composedDraftText: composedDraftText, fragments: fragments.map { .init(sequence: $0.sequence, text: $0.text) }
            )
        }
    }

    package struct StoreDraftOutcome {
        package let hadRuntime: Bool
        package let previousText: String
    }

    package struct RestoreDraftOutcome {
        package let draft: StoreDraftOutcome
        package let id: UUID
        package let tabID: UUID
        package let text: String
        package let message: String
        package let strategy: RestorationStrategyPayload
        package let operation: RestorationOperationPayload?

        package var event: AgentComposerDraftRestorationEvent {
            .init(id: id, tabID: tabID, text: text, message: message, strategy: strategy.strategy, operation: operation?.operation)
        }
    }

    package struct RestoreRejectedSubmissionOutcome {
        package let restored: Bool
        package let selectedWorkflow: AgentWorkflowDefinition?
    }

    package func storeDraftCommand(tabID: UUID, text: String, acknowledgingThrough sequence: UInt64) async -> StoreDraftOutcome {
        performStoreDraft(tabID: tabID, text: text, acknowledgingThrough: sequence)
    }

    package func performStoreDraft(tabID: UUID, text: String, acknowledgingThrough sequence: UInt64) -> StoreDraftOutcome {
        let outcome = StoreDraftOutcome(hadRuntime: scope?.sessions[tabID] != nil, previousText: self.text(for: tabID))
        store(tabID: tabID, text: text, acknowledgingThrough: sequence)
        return outcome
    }

    package func restoreDraftCommand(
        tabID: UUID, text: String, message: String, strategy: RestorationStrategyPayload, operation: RestorationOperationPayload?
    ) async -> RestoreDraftOutcome {
        performRestoreDraft(tabID: tabID, text: text, message: message, strategy: strategy, operation: operation)
    }

    package func performRestoreDraft(
        tabID: UUID, text: String, message: String, strategy: RestorationStrategyPayload, operation: RestorationOperationPayload?
    ) -> RestoreDraftOutcome {
        let draft = StoreDraftOutcome(hadRuntime: scope?.sessions[tabID] != nil, previousText: self.text(for: tabID))
        let event = restore(tabID: tabID, text: text, message: message, strategy: strategy.strategy, operation: operation?.operation)
        return .init(
            draft: draft, id: event.id, tabID: tabID, text: event.text, message: event.message,
            strategy: .init(event.strategy), operation: event.operation.map(RestorationOperationPayload.init)
        )
    }

    package func loadDraftSnapshotCommand(tabID: UUID) async -> DraftSnapshotPayload {
        let snapshot = loadSnapshot(tabID: tabID)
        return .init(text: snapshot.text, restorationSequence: snapshot.restorationSequence)
    }

    package func openUnsentTextCommand(
        in workspaceID: UUID?, workflow: @escaping @Sendable (String) -> AgentWorkflowDefinition?,
        locate: @escaping AgentUnsentTextStore.Locate
    ) async {
        await openUnsentText(in: workspaceID, workflow: workflow, locate: locate)?.value
    }

    package func hasUnshownTextCommand(for tabID: UUID) async -> Bool {
        hasUnshownText(for: tabID)
    }

    package func attachCommand(_ files: [AgentFileAttachment], tags: [AgentTaggedFileAttachment], tabID: UUID) async {
        attach(files, tags: tags, tabID: tabID)
    }

    package func addPendingTaggedFileCommand(_ attachment: AgentTaggedFileAttachment, tabID: UUID) async {
        if let session = scope?.sessions[tabID] {
            addPendingTaggedFile(attachment, to: session)
        } else if pendingTabDrafts[tabID]?.tags.contains(where: { $0.relativePath == attachment.relativePath }) != true {
            attach(tags: [attachment], tabID: tabID)
        }
    }

    package func restoreRejectedSubmissionCommand(
        tabID: UUID, draftText: String, attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, workflowMutationGeneration: UInt64?, message: String
    ) async -> RestoreRejectedSubmissionOutcome {
        guard let session = scope?.sessions[tabID],
              restoreRejectedSubmission(
                  session: session, draftText: draftText, attachments: attachments, taggedFiles: taggedFiles,
                  workflow: workflow, workflowMutationGeneration: workflowMutationGeneration, message: message
              )
        else { return .init(restored: false, selectedWorkflow: nil) }
        return .init(restored: true, selectedWorkflow: session.selectedWorkflow)
    }

    package func clearComposerIfMatchingVersionCommand(tabID: UUID, acceptedVersion: UInt64, acceptedText: String) async -> Bool {
        clearComposerIfMatchingVersion(tabID: tabID, acceptedVersion: acceptedVersion, acceptedText: acceptedText)
    }

    // MARK: - Unsent text

    package var unsentTextStore = AgentUnsentTextStore.shared {
        didSet {
            scope?.noteUnsentTextStoreChanged(unsentTextStore)
        }
    }

    private var workspaceID: UUID?
    /// A workspace whose host is being installed and one waiting behind it can both have edits here.
    private var incoming: [UUID: UUID] = [:]
    private var isReturning = false
    private var workflow: @Sendable (String) -> AgentWorkflowDefinition? = { _ in nil }
    private var composerTextVersions: [UUID: UInt64] = [:]
    private var restoringTakeoverTabs: Set<UUID> = []
    private var migratingRecoveredTabs: Set<UUID> = []

    private struct RecoveredTakeover {
        let session: ObjectIdentifier
        let binding: AgentPersistentSessionBindingIdentity?
        let sessionID: UUID?
        let takeoverIDs: Set<UUID>
        let batchID: UUID?
    }

    private var pendingRecoveredTakeovers: [UUID: RecoveredTakeover] = [:]

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
        for tabID in scope.sessions.keys {
            refreshCachedDraft(tabID)
        }
    }

    /// Keeps this workspace's unsent text from now on, and shows what was saved in the tabs already open.
    @discardableResult
    package func openUnsentText(
        in workspaceID: UUID?, workflow: @escaping @Sendable (String) -> AgentWorkflowDefinition?,
        locate: @escaping AgentUnsentTextStore.Locate
    ) -> Task<Void, Never>? {
        if self.workspaceID != workspaceID { pendingRecoveredTakeovers.removeAll() }
        self.workspaceID = workspaceID
        self.workflow = workflow
        guard let workspaceID else { return nil }
        unsentTextStore.open(workspaceID, locate: locate)
        for session in scope?.sessions.values.filter(\.composerState.hasDraft) ?? [] {
            composerInputChanged(session)
        }
        for (tabID, draft) in pendingTabDrafts where incoming[tabID] == nil {
            // A retried switch copies the text of the chats it closed. That is saved already, with its files.
            let saved = unsentTextStore.claim(tabID, in: workspaceID, for: self) {
                $0.owner === self && $0.draft.queuedID == nil && $0.draft.text == draft.text
            }
            guard saved.isEmpty else { continue }
            pendingTabDrafts[tabID] = nil
            setPendingDraft(draft, tabID: tabID)
        }
        return Task { [weak self, unsentTextStore] in
            await unsentTextStore.synchronize(workspaceID)
            guard let self, self.workspaceID == workspaceID, let scope else { return }
            // The composer shows only the newest restoration, so the tab on screen goes last.
            for isOnScreen in [false, true] {
                for session in scope.sessions.values where scope.presentation.isActivelyPresenting(session) == isOnScreen {
                    takeUnsentText(for: session)
                }
            }
        }
    }

    /// Leave superseded input in its own workspace's store, free for the next editor to take.
    package func releaseIncomingDrafts(except workspaceID: UUID? = nil, keeping installing: UUID?) {
        for (tabID, id) in incoming where id != workspaceID && id != installing {
            incoming[tabID] = nil
            guard pendingTabDrafts[tabID] != nil else { continue }
            pendingTabDrafts[tabID] = nil
            releaseUnsentText(tabID, in: id)
        }
    }

    /// Saves what is typed into these tabs under their own workspace, also if it can't be opened.
    package func expect(tabIDs: Set<UUID>, of workspaceID: UUID?, keeping installing: UUID? = nil, from previous: AgentSessionDraftRuntime? = nil, locate: @escaping AgentUnsentTextStore.Locate) {
        releaseIncomingDrafts(except: workspaceID, keeping: installing)
        defer { previous?.releaseIncomingDrafts(keeping: installing) }
        guard let workspaceID, workspaceID != self.workspaceID else { return }
        unsentTextStore.openIfNeeded(workspaceID, locate: locate)
        tabIDs.forEach { incoming[$0] = workspaceID }
        if let previous {
            for (id, draft) in previous.pendingTabDrafts where tabIDs.contains(id) && previous.scope?.sessions[id] == nil {
                pendingTabDrafts[id] = draft
                previous.pendingTabDrafts[id] = nil
                _ = unsentTextStore.claim(id, in: workspaceID, for: self) { $0.owner === previous && $0.draft.queuedID == nil && $0.draft == draft }
                if let old = previous.workspaceID, old != workspaceID { unsentTextStore.record(nil, for: id, in: old, by: previous) }
            }
        }
        // The composer shows the new tabs a moment before this.
        for (tabID, draft) in pendingTabDrafts where tabIDs.contains(tabID) {
            if let previous = self.workspaceID { unsentTextStore.record(nil, for: tabID, in: previous, by: self) }
            unsentTextStore.record(draft, for: tabID, in: workspaceID, by: self)
        }
    }

    /// Runs `body` without recording synthetic intermediate composer mutations to `UnsentText.json`.
    package func suppressingComposerInputChanges(for tabID: UUID, _ body: () -> Void) {
        let inserted = restoringTakeoverTabs.insert(tabID).inserted
        defer { if inserted { restoringTakeoverTabs.remove(tabID) } }
        body()
    }

    /// Runs on every keystroke.
    package func composerInputChanged(_ session: AgentTabSession) {
        if writingDraftTabID != session.tabID, scope?.sessions[session.tabID] === session { refreshCachedDraft(session.tabID) }
        // Teardown rearranges the queue. That is neither typing nor sending.
        guard let workspaceID, let scope, !scope.isRetiring, draftOwner(session.tabID) === session,
              !restoringTakeoverTabs.contains(session.tabID) else { return }
        let draft = session.composerState.unsentDraft
        guard draft.map({ chatKeeps($0, of: session) }) != true else { return }
        // Files return before their text, so only a cleared composer ends a returned message's copy.
        let isCleared = draft == nil && !isReturning
        let batchID = pendingRecoveredTakeover(for: session)?.batchID
        unsentTextStore.record(draft, for: session.tabID, in: workspaceID, by: self, shownIn: session, preservingTakeoverID: batchID) {
            isCleared && !Self.isInChat($0, session)
        }
    }

    /// Shows a tab's saved text once its chat has loaded, except what another window still shows.
    package func takeUnsentText(for session: AgentTabSession) {
        if scope?.sessions[session.tabID] === session { refreshCachedDraft(session.tabID) }
        guard let workspaceID, let scope, draftOwner(session.tabID) === session else { return }
        guard session.persistentSessionBindingIdentity == nil || session.hasLoadedPersistedState else {
            if !session.composerState.hasDraft { releaseUnsentText(session.tabID, in: workspaceID) }
            return
        }
        // The chat's own file already returned these. Taking text drops their IDs, so the copies must be known by then.
        let returned = session.composerState.recoveredQueue.compactMap(\.queuedID)
        guard returned.isEmpty || unsentTextStore.isRead(workspaceID) else { return }
        // During a switch the tab still has the old chat's ID, but its composer goes to the next one.
        if let chatID = session.activeAgentSessionID, !session.bindingTransitionInProgress,
           unsentTextStore.moveKept(ofChat: chatID, to: session.tabID, in: workspaceID)
        {
            session.composerState.returnedToChatID = chatID
        }
        unsentTextStore.drop(session.tabID, in: workspaceID) {
            $0.takenOverRecoveredIDs.isEmpty && $0.draft.queuedID.map(returned.contains) == true
        }
        let entries = unsentTextStore.claim(session.tabID, in: workspaceID, for: self, showingIn: session) {
            ($0.takenOverRecoveredIDs.isEmpty || session.composerState.recoveredQueue.isEmpty)
                && $0.draft.queuedID.map { Self.isInChat($0, session) } != true
                && ($0.owner === self || $0.owner?.shows(session.tabID) != true)
        }
        guard !entries.isEmpty else { return }
        defer { refreshCachedDraft(session.tabID) }
        // Publish the recovered editor as one draft, not a text-only snapshot missing its chips.
        let isTakingOver = entries.contains { !$0.takenOverRecoveredIDs.isEmpty } && restoringTakeoverTabs.insert(session.tabID).inserted
        defer {
            if isTakingOver {
                restoringTakeoverTabs.remove(session.tabID)
                composerInputChanged(session)
            }
        }
        session.noteReturnedAgentsMapMessages(entries.count { $0.draft.pendingAgentsMapMessage == true && $0.draft.queuedID != nil })
        let existing = session.draftText
        let workflow = session.selectedWorkflow ?? entries.lazy.compactMap { entry in
            entry.draft.workflowID.flatMap { self.workflow($0) }
        }.first
        // Equal text from anywhere else can be a second message.
        let text = entries.filter { $0.owner !== self || $0.draft.queuedID != nil || $0.draft.text != existing }
            .map { $0.draft.reviewText(selecting: workflow?.id) }.filter { !$0.isEmpty }.joined(separator: "\n")
        if !text.isEmpty {
            // It is older than what was typed here since, but newer than messages the chat's own file returned.
            let isOlder = session.composerState.recoveredQueue.isEmpty
            let composed = AgentComposerDraftRestorationReducer.compose(
                restoredText: isOlder ? text : existing, above: isOlder ? existing : text
            )
            restore(
                tabID: session.tabID, text: composed, message: "Restored unsent text", strategy: .replaceAlways,
                operation: .init(
                    rejectedDraftText: text, draftTextBeforeRestoration: existing, composedDraftText: composed, fragments: []
                ), isReturned: false
            )
        }
        _ = Self.restoreAttachments(session: session, attachments: entries.flatMap(\.draft.attachments), taggedFiles: entries.flatMap(\.draft.tags))
        if session.selectedWorkflow == nil { session.selectedWorkflow = workflow }
        let missingFiles = entries.map(\.missingFiles).reduce(0, +)
        if missingFiles > 0 {
            session.attachmentNotice = (UUID(), "Could not restore \(missingFiles) attached file(s). Reattach them before sending.")
        }
        scope.presentation.bindingChanged(session)
        if !session.composerState.recoveredQueue.isEmpty {
            Self.preserveQueuedEditor(session)
            scope.persistence.scheduleSave(for: session)
        }
    }

    /// Its tab shows another chat now, so the text waits for its own chat.
    package func keep(_ text: String, forChat sessionID: UUID) {
        guard let workspaceID else { return }
        unsentTextStore.keep(text, ofChat: sessionID, in: workspaceID)
        if let session = scope?.sessions.values.first(where: { $0.activeAgentSessionID == sessionID }) {
            takeUnsentText(for: session)
        }
    }

    /// The tab has another chat now. A draft that came back to the previous one waits there again.
    package func returnDraftToItsChat(from session: AgentTabSession) {
        guard workspaceID != nil, let chatID = session.composerState.returnedToChatID, chatID != session.activeAgentSessionID else { return }
        let text = session.draftText
        session.draftText = ""
        ledger.retireRecovery(tabID: session.tabID)
        keep(text, forChat: chatID)
    }

    /// Whether a tab without a session needs one to show its saved text.
    package func hasUnshownText(for tabID: UUID) -> Bool {
        guard let workspaceID, let scope, scope.sessions[tabID] == nil else { return false }
        var isUnshown = false
        _ = unsentTextStore.claim(tabID, in: workspaceID, for: nil) { entry in
            if entry.owner !== self, entry.owner?.shows(tabID) != true { isUnshown = true }
            return false
        }
        return isUnshown
    }

    /// Queuing or sending empties the composer. This copy stays until a finished save has the message.
    package func keepCopy(_ draft: AgentQueuedDraft?, for session: AgentTabSession) {
        guard let workspaceID, let draft, !draft.isEmpty else { return }
        unsentTextStore.record(
            draft, for: session.tabID, in: workspaceID, by: self,
            shownIn: draft.pendingAgentsMapMessage == true ? session : nil
        )
    }

    /// While closing, only a finished save ends a copy: whatever else has the text by now may go with the app.
    package func dropCopy(_ id: UUID, of tabID: UUID) {
        guard let workspaceID, let scope, !scope.isRetiring else { return }
        unsentTextStore.drop(tabID, in: workspaceID) { $0.draft.queuedID == id }
    }

    /// Waiting, on its way out, or sent. Otherwise the message went back to the composer.
    private static func isInChat(_ id: UUID, _ session: AgentTabSession) -> Bool {
        if let send = session.composerStartCancellation, send.attemptID == id, !send.didRestoreDraft { return true }
        return (session.pendingInstructions + session.composerState.dispatching).contains { $0.queuedTurn?.id == id }
            || session.directFollowUpDrafts.contains { $0.queuedID == id }
            || session.items.contains { $0.id == id }
    }

    /// Only a finished save lets the chat's own file replace this composer's entry. Until then a force-quit
    /// would lose a queued message, or what was typed next to a returned one.
    package func chatSaved(_ chat: AgentSession, for session: AgentTabSession) {
        guard let workspaceID else { return }
        unsentTextStore.drop(session.tabID, in: workspaceID) { entry in
            guard entry.takenOverRecoveredIDs.isEmpty, let id = entry.draft.queuedID else { return false }
            return chat.pendingComposerQueueRecovery?.contains { $0.queuedID == id } == true || chat.transcript?.hasRequest(id) == true
        }
        if let takeover = pendingRecoveredTakeover(for: session),
           !(chat.pendingComposerQueueRecovery ?? []).enumerated().contains(where: { occurrence, entry in
               takeover.takeoverIDs.contains(AgentUnsentTextStore.recoveredTakeoverID(
                   for: entry, occurrence: occurrence, sessionID: takeover.sessionID
               ))
           })
        {
            var ids = takeover.takeoverIDs
            if let batchID = takeover.batchID { ids.insert(batchID) }
            unsentTextStore.completeRecoveredTakeover(ids, for: session.tabID, in: workspaceID)
            pendingRecoveredTakeovers.removeValue(forKey: session.tabID)
        }
        // A closed chat's last save must not remove what its tab holds by now. Quitting parks other messages
        // beside the composer's own text, and one can have the same words.
        // Returned messages are merged into the composer's one entry, which cannot name them all. A crash
        // before this drop reaches the disk therefore shows them twice. Nothing is lost or sent twice.
        guard (scope?.sessions[session.tabID] ?? session) === session, pendingTabDrafts[session.tabID] == nil,
              let draft = session.composerState.unsentDraft, savesReturnedInput(session),
              [session.composerState.recoveredQueue, chat.pendingComposerQueueRecovery ?? []].allSatisfy({ queue in
                  queue.contains { $0.queuedID == nil && $0 == draft }
              }) else { return }
        unsentTextStore.record(nil, for: session.tabID, in: workspaceID, by: self) { !Self.isInChat($0, session) }
    }

    private func setPendingDraft(_ draft: AgentQueuedDraft, tabID: UUID) {
        let previous = pendingTabDrafts[tabID]
        let draft = draft.isEmpty ? nil : draft
        pendingTabDrafts[tabID] = draft
        guard let workspaceID = incoming[tabID] ?? workspaceID else { return }
        if previous == nil { releaseUnsentText(tabID, in: workspaceID) }
        unsentTextStore.record(draft, for: tabID, in: workspaceID, by: self)
    }

    /// Text from an earlier visit to this tab is not on screen now, so typing must not replace it.
    private func releaseUnsentText(_ tabID: UUID, in workspaceID: UUID) {
        _ = unsentTextStore.claim(tabID, in: workspaceID, for: nil) { $0.owner === self }
    }

    private func shows(_ tabID: UUID) -> Bool {
        // A host that is ending shows no tab without a chat, so the next one can take that text.
        guard let scope else { return false }
        return pendingTabDrafts[tabID] != nil && !scope.isRetiring || scope.sessions[tabID].map { scope.presentation.hasPresenter(for: $0) } == true
    }

    /// Input returned to a chat that can save belongs to the chat's own file.
    private func chatKeeps(_ draft: AgentQueuedDraft, of session: AgentTabSession) -> Bool {
        savesReturnedInput(session) && session.composerState.recoveredQueue.contains(draft)
    }

    package func savesReturnedInput(_ session: AgentTabSession) -> Bool {
        session.hasLoadedPersistedState && session.qualifiedRestorationReadiness.isAuthoritative
    }

    // MARK: - Composer queue

    /// Stores the waiting input before consuming its staged editor state.
    package func enqueueComposerInstruction(
        _ instruction: AgentRunPendingInstruction, for session: AgentTabSession, acceptedVersion: UInt64
    ) -> Bool {
        guard let turn = instruction.queuedTurn, let raw = instruction.localDraftText else { return false }
        defer { refreshCachedDraft(session.tabID) }
        let firstAfterTurn = turn.delivery == .steerWhenReady
            ? session.pendingInstructions.firstIndex { $0.queuedTurn?.delivery == .afterTurn } : nil
        session.pendingInstructions.insert(instruction, at: firstAfterTurn ?? session.pendingInstructions.endIndex)
        keepCopy(.init(instruction), for: session)
        session.composerState.recoveredQueue.removeAll()
        session.noteAcceptedTaskInput()
        let fileIDs = Set(turn.attachments.map(\.id))
        let tagIDs = Set(turn.tags.map(\.id))
        session.pendingFileAttachments.removeAll { fileIDs.contains($0.id) }
        session.pendingTaggedFileAttachments.removeAll { tagIDs.contains($0.id) }
        let clearedWorkflow = session.userWorkflowSelectionMutationGeneration == turn.workflowGeneration
        if clearedWorkflow { session.selectedWorkflow = nil }
        if scope?.sessions[session.tabID] === session, session.draftText.utf8.elementsEqual(raw.utf8) {
            clearComposerIfMatchingVersion(tabID: session.tabID, acceptedVersion: acceptedVersion, acceptedText: raw)
        }
        return clearedWorkflow
    }

    package func cancelQueuedComposerInstruction(_ id: UUID, for session: AgentTabSession) -> Bool {
        guard let instruction = session.takeQueuedComposerInstruction(id), let turn = instruction.queuedTurn else { return false }
        restoreRejectedSubmission(
            session: session, draftText: turn.restorationText(for: session, draft: instruction.localDraftText ?? ""),
            attachments: turn.attachments, taggedFiles: turn.tags, workflow: turn.workflow,
            workflowMutationGeneration: turn.workflowGeneration, message: "Returned queued message to the composer"
        )
        if !turn.attachments.isEmpty, scope?.sessions[session.tabID] === session,
           instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        {
            Self.preserveQueuedEditor(session)
        }
        return true
    }

    package func markComposerQueueChanged(_ session: AgentTabSession) {
        session.isDirty = true
    }

    // MARK: - Recovery

    @discardableResult
    package func clearMigratedRecoveredMessages(
        for session: AgentTabSession, expectedBinding: AgentPersistentSessionBindingIdentity?
    ) -> Bool {
        guard let scope, !scope.isRetiring, scope.sessions[session.tabID] === session,
              session.persistentSessionBindingIdentity == expectedBinding else { return false }
        session.composerState.recoveredQueue.removeAll()
        session.isDirty = true
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session)
        return true
    }

    private func pendingRecoveredTakeover(for session: AgentTabSession) -> RecoveredTakeover? {
        guard let takeover = pendingRecoveredTakeovers[session.tabID], takeover.session == ObjectIdentifier(session),
              takeover.binding == session.persistentSessionBindingIdentity else { return nil }
        return takeover
    }

    /// Hydration hands over the saved recovery queue before applying it to the editor.
    @discardableResult
    package func migrateRecoveredMessagesIfNeeded(
        for session: AgentTabSession, entries: [AgentQueuedDraft]? = nil,
        clearChatCopy: (@AgentSessionActor (AgentTabSession, AgentPersistentSessionBindingIdentity?) -> Bool)? = nil
    ) async -> Bool {
        let recoveredEntries = entries ?? session.composerState.recoveredQueue
        guard !recoveredEntries.isEmpty, let workspaceID, let scope, !scope.isRetiring,
              draftOwner(session.tabID) === session, session.pendingInstructions.isEmpty,
              pendingRecoveredTakeover(for: session) == nil,
              migratingRecoveredTabs.insert(session.tabID).inserted else { return false }
        defer { migratingRecoveredTabs.remove(session.tabID) }
        let expectedBinding = session.persistentSessionBindingIdentity
        let expectedSessionID = session.activeAgentSessionID
        let expectedWorkspaceID = workspaceID
        func isCurrent() -> Bool {
            self.workspaceID == expectedWorkspaceID && !scope.isRetiring && draftOwner(session.tabID) === session
                && session.persistentSessionBindingIdentity == expectedBinding && session.activeAgentSessionID == expectedSessionID
                && session.pendingInstructions.isEmpty
        }

        guard await unsentTextStore.synchronizeConfirmingWrite(expectedWorkspaceID), isCurrent() else { return false }
        let (takeoverIDs, batchID) = unsentTextStore.recordRecoveredTakeover(
            recoveredEntries, for: session.tabID, in: expectedWorkspaceID, sessionID: expectedSessionID, by: self
        )
        guard await unsentTextStore.synchronizeConfirmingWrite(expectedWorkspaceID), isCurrent(),
              !takeoverIDs.isEmpty else { return false }
        pendingRecoveredTakeovers[session.tabID] = .init(
            session: ObjectIdentifier(session), binding: expectedBinding, sessionID: expectedSessionID, takeoverIDs: takeoverIDs, batchID: batchID
        )
        guard clearChatCopy?(session, expectedBinding) ?? clearMigratedRecoveredMessages(for: session, expectedBinding: expectedBinding) else {
            pendingRecoveredTakeovers.removeValue(forKey: session.tabID)
            return false
        }
        if isCurrent() { takeUnsentText(for: session) }
        return true
    }

    /// A dequeued turn can be refused after the scope has fenced new starts. Put it
    /// ahead of its still-queued siblings and leave the retiring editor untouched.
    @discardableResult
    package func recoverRetiringTurn(_ instruction: AgentRunPendingInstruction, for session: AgentTabSession) -> Bool {
        guard let scope, scope.membership(of: session)?.isCurrent == true,
              let fence = instruction.stopFence, fence.binding == session.persistentSessionBindingIdentity,
              let draft = AgentQueuedDraft(instruction) else { return false }
        return park(draft, for: session)
    }

    /// The composer of a closing chat is saved nowhere, so a message that returns there goes to the chat's own file.
    package func park(_ draft: AgentQueuedDraft, for session: AgentTabSession) -> Bool {
        guard let scope, scope.isRetiring else { return false }
        if !draft.isEmpty, !session.composerState.recoveredQueue.contains(where: { $0.queuedID == draft.queuedID }) {
            session.composerState.recoveredQueue.insert(draft, at: 0)
            session.isDirty = true
        }
        return true
    }

    /// The composer can still be empty here. That is not the user clearing it.
    private func expectReturnedText(in session: AgentTabSession) {
        isReturning = true
        defer { isReturning = false }
        Self.preserveQueuedEditor(session)
    }

    /// Save the merged editor only when it contains input returned from the queue.
    package static func preserveQueuedEditor(_ session: AgentTabSession) {
        session.composerState.recoveredQueue = [
            .init(
                text: session.draftText,
                attachments: session.pendingFileAttachments,
                tags: session.pendingTaggedFileAttachments,
                workflow: session.selectedWorkflow
            )
        ]
        session.isDirty = true
    }

    /// A rejected start has no subsequent terminal event to drain its siblings.
    @discardableResult
    package func recoverFileQueue(_ session: AgentTabSession, head: AgentRunPendingInstruction? = nil, message: String) -> Bool {
        guard let scope, !scope.isRetiring, let membership = scope.membership(of: session) else { return false }
        let binding = session.persistentSessionBindingIdentity
        let pending = session.pendingInstructions.filter { $0.queuedTurn != nil && $0.stopFence?.binding == binding }
        let entries = (head.map { [$0] } ?? []) + pending
        let turns = entries.compactMap(\.queuedTurn)
        guard turns.contains(where: { !$0.attachments.isEmpty || !$0.tags.isEmpty }) else { return false }
        let ids = Set(pending.compactMap { $0.queuedTurn?.id })
        session.pendingInstructions.removeAll { $0.queuedTurn.map { ids.contains($0.id) } == true }
        let single = turns.count == 1 ? turns.first : nil
        let text = entries.compactMap { instruction -> String? in
            guard let draft = AgentQueuedDraft(instruction) else { return nil }
            return single?.restorationText(for: session, draft: draft.text) ?? draft.reviewText(selecting: nil)
        }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
        restoreRejectedSubmission(
            session: session, draftText: text, attachments: turns.flatMap(\.attachments), taggedFiles: turns.flatMap(\.tags),
            workflow: single?.workflow, workflowMutationGeneration: single?.workflowGeneration, message: message
        )
        if membership.isCurrent, session.persistentSessionBindingIdentity == binding {
            Self.preserveQueuedEditor(session)
            scope.persistence.scheduleSave(for: session)
            scope.presentation.requestUIRefresh(for: session, urgent: true)
        }
        return true
    }

    /// Another window's text goes back to that window. Once it is gone, keep the text with this writer and save it.
    package func returnToPeer(_ peer: any AgentPeerComposerInput, for session: AgentTabSession) {
        guard !peer.restore() else { return dropCopy(peer.id, of: session.tabID) }
        guard let scope, !scope.hasReleasedWriterClaims else { return }
        if !scope.isRetiring, scope.sessions[session.tabID] === session {
            restore(tabID: session.tabID, text: peer.text, message: "Restored a message from a closed window", strategy: .prependAlways)
            Self.preserveQueuedEditor(session)
            scope.persistence.scheduleSave(for: session)
        } else {
            session.composerState.recoveredQueue.insert(.init(text: peer.text, tags: [], workflow: nil, queuedID: peer.id), at: 0)
            session.isDirty = true
        }
    }

    /// Returns other windows' text to them and leaves the text this writer's own composer should get back.
    package func takeLocalDrafts(
        _ queued: [AgentReturnedInput], for session: AgentTabSession
    ) -> [String] {
        let editorIsOpen = scope.map { !$0.isRetiring && !$0.hasReleasedWriterClaims && $0.sessions[session.tabID] === session } == true
        var local: [String] = []
        var keptClosedWindowText = false
        // Each return lands above the window's current text, so go backwards to keep the order sent.
        for item in queued.reversed() {
            if let peer = item.peer?.input {
                guard editorIsOpen else {
                    returnToPeer(peer, for: session)
                    continue
                }
                // A closed window's text keeps its place among the messages returned here.
                guard !peer.restore() else {
                    dropCopy(peer.id, of: session.tabID)
                    continue
                }
                keptClosedWindowText = true
                local.append(peer.text)
            } else if !park(item.draft, for: session) {
                local.append(item.draft.text)
            }
        }
        if keptClosedWindowText {
            // The caller's restore updates this saved editor.
            expectReturnedText(in: session)
            scope?.persistence.scheduleSave(for: session)
        }
        return local.reversed().filter { $0.contains { !$0.isWhitespace } }
    }

    package func makeRunHooks() -> AgentQueuedWorkRecoveryHooks {
        .init(
            restoreDraftText: { [self] session, text, message, strategy in
                guard let scope, !scope.hasReleasedWriterClaims else { return }
                // Compose-tab removal detaches the live object before joining cancellation.
                // Preserve its unsent work in the existing per-tab pending storage, but never
                // redirect that recovery into a different live object reusing the tab ID.
                if let current = scope.sessions[session.tabID], current !== session { return }
                _ = restore(tabID: session.tabID, text: text, message: message, strategy: strategy)
            },
            isCurrentSessionBinding: { [self] session, fence in
                scope?.sessions[session.tabID] === session
                    && session.persistentSessionBindingIdentity == fence.binding
            },
            takeLocalDrafts: { [self] in takeLocalDrafts($1, for: $0) },
            restoreRouteRefusedUnsentTurn: { [self] session, userItemID, message, context in
                _ = restoreRouteRefusedUnsentTurn(session: session, userItemID: userItemID, message: message, context: context)
            }
        )
    }

    /// Keep the user's own files and workflow associated with the undelivered
    /// instruction. A reused tab cannot inherit another binding's draft.
    package static func restoreLocalFollowUpInputs(
        _ session: AgentTabSession, where included: (AgentRunPendingInstruction) -> Bool = { _ in true }
    ) -> [AgentReturnedInput] {
        let all = session.pendingInstructions.filter {
            $0.stopFence == nil || $0.stopFence?.binding == session.persistentSessionBindingIdentity
        }
        let pending = all.filter(included)
        let turns = pending.compactMap(\.queuedTurn)
        let files = pending.flatMap { $0.queuedTurn?.attachments ?? $0.localACPSegments.flatMap(\.attachments) }
        let tagged = pending.flatMap { instruction in
            instruction.queuedTurn?.tags ?? instruction.localACPSegments.flatMap(\.taggedFileAttachments)
        }
        if restoreAttachments(
            session: session, attachments: files, taggedFiles: tagged
        ) || !turns.isEmpty {
            session.isDirty = true
        }
        let local = pending.filter { !$0.restorableDrafts.isEmpty }
        session.withdrawUnsentRows(Set(local.compactMap(\.rowID)))
        if local.count == 1, all.count(where: { !$0.restorableDrafts.isEmpty }) == 1, let turn = turns.first,
           session.selectedWorkflow == nil, session.userWorkflowSelectionMutationGeneration == turn.workflowGeneration
        {
            session.selectedWorkflow = turn.workflow
            return local.flatMap(\.restorableDrafts)
        }
        return local.flatMap { instruction in
            guard let draft = AgentQueuedDraft(instruction) else { return instruction.restorableDrafts }
            return [(draft: .init(text: draft.reviewText(selecting: nil), tags: [], workflow: nil, queuedID: draft.queuedID), peer: nil)]
        }
    }

    /// Prepend undelivered files in submission order without replacing newer chips.
    package static func restoreAttachments(
        session: AgentTabSession, attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment]
    ) -> Bool {
        guard !attachments.isEmpty || !taggedFiles.isEmpty else { return false }
        var changed = false
        var existingImages = Set(session.pendingFileAttachments.map(\.id))
        let restoredImages = attachments.filter { existingImages.insert($0.id).inserted }
        if !restoredImages.isEmpty {
            session.pendingFileAttachments = restoredImages + session.pendingFileAttachments
            changed = true
        }
        var existingPaths = Set(session.pendingTaggedFileAttachments.map(\.relativePath))
        let restoredFiles = taggedFiles.filter { existingPaths.insert($0.relativePath).inserted }
        if !restoredFiles.isEmpty {
            session.pendingTaggedFileAttachments = restoredFiles + session.pendingTaggedFileAttachments
            changed = true
        }
        return changed
    }

    /// Recovery belongs to the original runtime, even with no attached composer. A recycled tab
    /// object must never receive the rejected input's draft, attachments, or workflow.
    @discardableResult
    package func restoreRejectedSubmission(
        session: AgentTabSession, draftText: String,
        attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, workflowMutationGeneration: UInt64?, message: String
    ) -> Bool {
        guard let scope, let membership = scope.membership(of: session) else { return false }
        let originalWorkflowGeneration = session.userWorkflowSelectionMutationGeneration
        var changed = Self.restoreAttachments(session: session, attachments: attachments, taggedFiles: taggedFiles)
        if let workflow, let workflowMutationGeneration,
           session.userWorkflowSelectionMutationGeneration == workflowMutationGeneration,
           session.selectedWorkflow == nil
        {
            session.selectedWorkflow = workflow
            changed = true
        }
        if changed {
            session.isDirty = true
            scope.presentation.bindingChanged(session)
            scope.persistence.scheduleSave(for: session)
        }
        guard scope.membership(of: session)?.identity == membership.identity else { return false }
        let existingDraft = text(for: session.tabID)
        let composed = AgentComposerDraftRestorationReducer.compose(restoredText: draftText, above: existingDraft)
        let restoredGeneration = session.draftMutationGeneration &+ (composed == existingDraft ? 0 : 1)
        restore(
            tabID: session.tabID,
            text: composed,
            message: message,
            strategy: .replaceAlways,
            operation: .init(
                rejectedDraftText: draftText,
                draftTextBeforeRestoration: existingDraft,
                composedDraftText: composed,
                fragments: []
            )
        )
        return scope.membership(of: session)?.identity == membership.identity
            && session.draftMutationGeneration == restoredGeneration && session.draftText == composed
            && session.userWorkflowSelectionMutationGeneration == originalWorkflowGeneration
    }

    /// Deletion admission detaches the composer immediately. Text, files and tags added later belong to the tab.
    package func isLeaving(_ session: AgentTabSession) -> Bool {
        guard let scope, let id = session.activeAgentSessionID else { return false }
        return scope.store.deletionStatus(id) != .live
    }

    private func draftOwner(_ tabID: UUID) -> AgentTabSession? {
        scope?.sessions[tabID].flatMap { isLeaving($0) ? nil : $0 }
    }

    package func addPendingTaggedFile(_ attachment: AgentTaggedFileAttachment, to session: AgentTabSession) {
        guard !session.pendingTaggedFileAttachments.contains(where: { $0.relativePath == attachment.relativePath }) else { return }
        attach(tags: [attachment], tabID: session.tabID)
    }

    package func attach(_ files: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment] = [], tabID: UUID) {
        if let scope, let session = draftOwner(tabID) {
            session.pendingFileAttachments += files
            session.pendingTaggedFileAttachments += tags
            refreshCachedDraft(tabID)
            session.isDirty = true
            scope.presentation.bindingChanged(session)
            scope.persistence.scheduleSave(for: session)
        } else {
            let draft = pendingTabDrafts[tabID]
            setPendingDraft(.init(
                text: draft?.text ?? "", attachments: (draft?.attachments ?? []) + files, tags: (draft?.tags ?? []) + tags, workflow: nil
            ), tabID: tabID)
        }
    }

    /// Text is reconciled again after the switch. Move chips once, even if there is no text.
    package func movePendingAttachments(for tabID: UUID, to destination: AgentSessionDraftRuntime) {
        guard destination !== self, scope?.sessions[tabID] == nil, let draft = pendingTabDrafts[tabID],
              !draft.attachments.isEmpty || !draft.tags.isEmpty else { return }
        let current = destination.cachedDraftState(for: tabID)
        var ids = Set(current.pendingAttachments.map(\.id))
        var paths = Set(current.pendingTaggedFiles.map(\.relativePath))
        let files = draft.attachments.filter { ids.insert($0.id).inserted }
        let tags = draft.tags.filter { paths.insert($0.relativePath).inserted }
        if !files.isEmpty || !tags.isEmpty { destination.attach(files, tags: tags, tabID: tabID) }

        let remaining = AgentQueuedDraft(text: draft.text, tags: [], workflow: nil)
        if !draft.text.isEmpty {
            pendingTabDrafts[tabID] = remaining
        } else if destination.workspaceID == nil,
                  let savedIn = incoming[tabID] ?? workspaceID
        {
            // Keep the saved copy until the arriving host opens its unsent text.
            _ = unsentTextStore.claim(tabID, in: savedIn, for: destination) {
                $0.owner === self && $0.draft == draft
            }
            pendingTabDrafts[tabID] = nil
        } else {
            setPendingDraft(remaining, tabID: tabID)
        }
    }

    package func text(for tabID: UUID) -> String {
        pendingTabDrafts[tabID]?.text ?? draftOwner(tabID)?.draftText ?? ""
    }

    package func composerTextVersion(for tabID: UUID) -> UInt64 {
        composerTextVersions[tabID, default: 0]
    }

    @discardableResult
    package func clearComposerIfMatchingVersion(tabID: UUID, acceptedVersion: UInt64, acceptedText: String) -> Bool {
        guard composerTextVersion(for: tabID) == acceptedVersion,
              text(for: tabID).utf8.elementsEqual(acceptedText.utf8) else { return false }
        let acceptedSequence = ledger.tabs[tabID]?.storedDraftSequence ?? 0
        store(tabID: tabID, text: "", acknowledgingThrough: acceptedSequence)
        return true
    }

    package func write(tabID: UUID, text: String) {
        let previousWritingTabID = writingDraftTabID
        writingDraftTabID = tabID
        defer { writingDraftTabID = previousWritingTabID }
        // Store and both restoration paths share this write boundary, including equal-text edits.
        composerTextVersions[tabID, default: 0] &+= 1
        if text.isEmpty { missedReturnMessages[tabID] = nil }
        if let scope, let session = draftOwner(tabID) {
            // Left over from a deletion that failed.
            if let kept = pendingTabDrafts.removeValue(forKey: tabID),
               Self.restoreAttachments(session: session, attachments: kept.attachments, taggedFiles: kept.tags)
            {
                scope.presentation.bindingChanged(session)
            }
            let previous = session.draftText
            if previous != text {
                let editingRecovery = !session.composerState.recoveredQueue.isEmpty
                session.draftText = text
                if editingRecovery {
                    session.isDirty = true
                    scope.persistence.scheduleSave(for: session)
                }
            }
            refreshCachedDraft(tabID)
            scope.presentation.draftChanged(session, previousText: previous)
        } else {
            let draft = pendingTabDrafts[tabID]
            setPendingDraft(.init(text: text, attachments: draft?.attachments ?? [], tags: draft?.tags ?? [], workflow: nil), tabID: tabID)
            refreshCachedDraft(tabID)
        }
    }

    @discardableResult
    package func restore(
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentDraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil,
        isReturned: Bool = true
    ) -> AgentComposerDraftRestorationEvent {
        let receivingSession = scope?.sessions[tabID]
        let restoredText: String
        let restoredStrategy: AgentDraftRestorationStrategy
        let baseOperation: AgentComposerDraftRestorationOperation?
        if case .prependAlways = strategy, operation == nil {
            let existingDraft = self.text(for: tabID)
            restoredText = AgentComposerDraftRestorationReducer.compose(restoredText: text, above: existingDraft)
            restoredStrategy = .replaceAlways
            baseOperation = .init(
                rejectedDraftText: text, draftTextBeforeRestoration: existingDraft,
                composedDraftText: restoredText, fragments: []
            )
        } else {
            restoredText = text
            restoredStrategy = strategy
            baseOperation = operation
        }
        let priorWritingTabID = writingDraftTabID
        writingDraftTabID = tabID
        let restoredOperation = baseOperation.map { operation in
            AgentComposerDraftRestorationOperation(
                rejectedDraftText: operation.rejectedDraftText,
                draftTextBeforeRestoration: operation.draftTextBeforeRestoration,
                composedDraftText: operation.composedDraftText,
                fragments: operation.rejectedDraftText.isEmpty ? [] : ledger.append(tabID: tabID, text: operation.rejectedDraftText)
            )
        }
        if isReturned, baseOperation != nil, let scope, let receivingSession, !scope.isRetiring, savesReturnedInput(receivingSession),
           !restoredText.isEmpty || receivingSession.composerState.hasDraft
        {
            // Before the text changes, or the entry would briefly hold the returned message as well.
            expectReturnedText(in: receivingSession)
            scope.persistence.scheduleSave(for: receivingSession)
        }
        writingDraftTabID = priorWritingTabID
        write(tabID: tabID, text: restoredText)
        let event = AgentComposerDraftRestorationEvent(
            id: UUID(), tabID: tabID, text: restoredText, message: message,
            strategy: restoredStrategy, operation: restoredOperation
        )
        // A synchronous presentation observer may replace the tab while handling draftChanged.
        // Never deliver this originating restoration event to that replacement.
        if let scope, let receivingSession, scope.sessions[tabID] === receivingSession {
            if isReturned, !message.isEmpty, !scope.presentation.hasPresenter(for: receivingSession) {
                missedReturnMessages[tabID] = message
            }
            scope.presentation.draftRestored(receivingSession, event: event)
        }
        return event
    }

    package func store(tabID: UUID, text: String, acknowledgingThrough sequence: UInt64 = 0) {
        ledger.acknowledge(tabID: tabID, through: sequence)
        let pending = ledger.tabs[tabID]?.pendingFragments ?? []
        let storedText = pending.reduce(text) { result, fragment in
            AgentComposerDraftRestorationReducer.compose(restoredText: fragment.text, above: result)
        }
        let priorWritingTabID = writingDraftTabID
        writingDraftTabID = tabID
        ledger.markStoredDraft(tabID: tabID, through: pending.last?.sequence ?? sequence)
        writingDraftTabID = priorWritingTabID
        write(tabID: tabID, text: storedText)
    }

    package func loadSnapshot(tabID: UUID) -> AgentComposerDraftSnapshot {
        let snapshot = AgentComposerDraftSnapshot(
            text: text(for: tabID), restorationSequence: ledger.tabs[tabID]?.storedDraftSequence ?? 0
        )
        ledger.acknowledge(tabID: tabID, through: snapshot.restorationSequence)
        return snapshot
    }

    /// A recycled tab ID cannot redirect the originating runner's refusal into a successor.
    @discardableResult
    package func restoreRouteRefusedUnsentTurn(
        session: AgentTabSession, userItemID: UUID, message: String, context: AgentRefusedOpeningContext = .init()
    ) -> Bool {
        guard let scope, scope.sessions[session.tabID] === session,
              let index = session.items.firstIndex(where: { $0.id == userItemID })
        else { return false }
        let item = session.items[index]
        guard item.kind == .user,
              session.items[(index + 1)...].allSatisfy({ $0.kind == .error || context.returnedRows.contains($0.id) }),
              !item.hasNonLocalProvenance
        else { return false }
        guard session.withdrawUnsentRows([userItemID]) else { return false }
        if Self.restoreAttachments(
            session: session, attachments: item.attachments, taggedFiles: item.taggedFileAttachments
        ) {
            scope.presentation.bindingChanged(session)
        }
        // It goes above any newer draft.
        let returned = AgentQueuedDraft(
            text: item.returnedText(typed: context.typedText), attachments: item.attachments, tags: item.taggedFileAttachments,
            workflow: nil, queuedID: userItemID
        )
        for text in takeLocalDrafts([(draft: returned, peer: context.peer)], for: session) {
            restore(tabID: session.tabID, text: text, message: message, strategy: .prependAlways)
        }
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        scope.persistence.scheduleSave(for: session)
        return true
    }
}

package extension AgentTabSession {
    /// A queue receipt is final. Keep refused instructions out of replay, and return only the
    /// person's own Agents Map input to the editor or its saved queue during shutdown.
    func recoverUndeliveredMessages(_ messages: [AgentChatItem], with recovery: AgentQueuedWorkRecoveryHooks, checkoutChanged: Bool) {
        let senders = messages.compactMap(\.crossSessionAttribution)
        let notices = Dictionary(grouping: senders, by: \.sourceSessionID).values.compactMap { group -> String? in
            guard let name = group.first?.sourceDisplayName else { return nil }
            return group.count == 1 ? "A message from \(name) was not delivered." : "\(group.count) messages from \(name) were not delivered."
        }
        for text in notices.sorted() {
            appendDeliveryNotice(text)
        }
        let drafts = messages.compactMap(\.agentsMapDraft)
        if !drafts.isEmpty {
            let texts = recovery.takeLocalDrafts(self, drafts.map { (draft: $0, peer: nil) })
            if !texts.isEmpty {
                recovery.restoreDraftText(self, texts.joined(separator: "\n"), "Restored unsent input from \(AgentsMapDirectSend.shortName)", .prependAlways)
                _ = AgentSessionDraftRuntime.restoreAttachments(
                    session: self, attachments: drafts.flatMap(\.attachments), taggedFiles: drafts.flatMap(\.tags)
                )
                AgentSessionDraftRuntime.preserveQueuedEditor(self)
                noteReturnedAgentsMapMessages(drafts.count, checkoutChanged: checkoutChanged)
            }
        }
    }

    func noteReturnedAgentsMapMessages(_ count: Int, checkoutChanged: Bool = false) {
        guard count > 0 else { return }
        let reason = checkoutChanged ? " because the checkout changed" : ""
        appendDeliveryNotice(
            count == 1
                ? "A message from \(AgentsMapDirectSend.shortName) was not sent\(reason). It’s back in the message box."
                : "\(count) messages from \(AgentsMapDirectSend.shortName) were not sent\(reason). They’re back in the message box."
        )
    }

    private func appendDeliveryNotice(_ text: String) {
        appendItem(.system(text, sequenceIndex: nextSequenceIndex, recoveryDiagnostic: .init(
            reason: "agentInput", outcome: "notDispatched", text: text
        )))
    }

    /// Draft recovery owns only local rows. A provider queue can also prove nonlocal input was never written.
    @discardableResult
    func withdrawUnsentRows(
        _ ids: Set<UUID>, recoveringWith recovery: AgentQueuedWorkRecoveryHooks? = nil, checkoutChanged: Bool = false
    ) -> Bool {
        guard !ids.isEmpty else { return false }
        var rows: [AgentChatItem] = []
        let missing = ids.subtracting(liveItemIDs)
        if !missing.isEmpty {
            // Older requests may already live only in the compacted transcript.
            rows = transcript.turns.compactMap { turn in
                guard let request = turn.request, missing.contains(request.id),
                      recovery != nil || !request.hasNonLocalProvenance else { return nil }
                return request.toItem()
            }
        }
        rows += items.filter { ids.contains($0.id) && $0.kind == .user && (recovery != nil || !$0.hasNonLocalProvenance) }
        guard !rows.isEmpty else { return false }
        for row in rows.reversed() {
            let id = row.id
            retireRequestTurn(id)
            // Each removal can rebuild the chat at once and trim older rows, which moves the others.
            if let index = items.lastIndex(where: { $0.id == id }) {
                _ = removeItem(at: index)
            } else {
                // No live row removal will invalidate the cached presentation for this request.
                finishIncrementalSourceItemsMutation(.structural)
            }
        }
        let withdrawn = Set(rows.map(\.id))
        pendingTurnRuntimeAnchors.removeAll { withdrawn.contains($0.userItemID) }
        if let recovery { recoverUndeliveredMessages(rows, with: recovery, checkoutChanged: checkoutChanged) }
        isDirty = true
        return true
    }

    /// Call right before removing the row of a message taken back, since the removal can trigger a refresh.
    /// The positional merge would otherwise keep this turn, or fill its slot with the next request and
    /// retain that request twice. Output below the message is still in `items` and is rebuilt from there.
    /// A compacted turn cannot be rebuilt, so preserve its output and retire only its request.
    func retireRequestTurn(_ id: UUID) {
        AgentSessionLinkInvalidationSink.messageTakenBack?(id)
        let turns = transcript.turns
        guard let slot = turns.firstIndex(where: { $0.request?.id == id }) else { return }
        if turns[slot].retentionTier != .full {
            transcript.turns[slot].request = nil
        } else if slot == turns.firstIndex(where: { $0.retentionTier == .full }), let reply = leadingResponse(excluding: id) {
            // Exposing a reply creates a requestless turn before the next request.
            transcript.turns[slot] = .init(id: reply.id, startedAt: reply.timestamp)
        } else {
            transcript.turns.remove(at: slot)
        }
        transcriptProjectionsAreStale = true
    }

    private func leadingResponse(excluding id: UUID) -> AgentChatItem? {
        let policy = AgentTranscriptImportPolicy.liveSession(hidePendingQuestionToolCall: hasPendingQuestionUI)
        let first = items.lazy.filter {
            $0.id != id && AgentTranscriptIO.shouldIncludeLegacyItem($0, policy: policy)
        }.min { ($0.sequenceIndex, $0.timestamp) < ($1.sequenceIndex, $1.timestamp) }
        return first?.kind == .user ? nil : first
    }
}

package struct AgentComposerDraftRestorationEvent: Equatable, Identifiable {
    package let id: UUID
    package let tabID: UUID
    package let text: String
    package let message: String
    package let strategy: AgentDraftRestorationStrategy
    package let operation: AgentComposerDraftRestorationOperation?

    package init(
        id: UUID,
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentDraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil
    ) {
        self.id = id
        self.tabID = tabID
        self.text = text
        self.message = message
        self.strategy = strategy
        self.operation = operation
    }
}
