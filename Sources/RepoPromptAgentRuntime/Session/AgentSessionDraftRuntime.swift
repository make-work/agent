import Foundation
import RepoPromptDomainRuntime

/// User work belongs to the runtime, not the lifetime of its composer. The existing
/// fragment ledger remains the one acknowledgement authority; presentation only observes.
@MainActor
package final class AgentSessionDraftRuntime {
    private weak var scope: AgentSessionRuntimeStore.Scope?
    package var pendingTabDrafts: [UUID: String] = [:]
    package var ledger = AgentComposerDraftRestorationLedger()

    // MARK: - Unsent text on disk

    package var unsentTextStore = AgentUnsentTextStore.shared
    package var typingPause = Duration.milliseconds(500)
    private static let opened = NSHashTable<AgentSessionDraftRuntime>.weakObjects()
    private var location: WorkspaceSessionLocation?
    private var isShown: () -> Bool = { false }
    private var workflow: (String) -> AgentWorkflowDefinition? = { _ in nil }
    /// Tabs with an entry in the file.
    private var savedTabs: Set<UUID> = []
    /// Files, tags and workflow of tabs that have no session to hold them yet.
    private var waitingInput: [UUID: AgentUnsentTextStore.Entry] = [:]
    /// Tabs to read once typing pauses. The session can be archived or replaced before that.
    private var changedTabs: [UUID: AgentTabSession?] = [:]
    private var pause: Task<Void, Never>?

    package init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    /// Brings back the unsent text of the workspace that was just opened, and saves it from now on.
    /// `location` is `nil` where nothing may be saved, `tabs` when the list of tabs is incomplete.
    @discardableResult
    package func openUnsentText(
        at location: WorkspaceSessionLocation?, keeping tabs: Set<UUID>?, isShown: @escaping () -> Bool,
        workflow: @escaping (String) -> AgentWorkflowDefinition?, restore: @escaping (UUID, String) -> Void
    ) -> Task<Void, Never>? {
        saveChangedInput()
        self.location = location
        self.isShown = isShown
        self.workflow = workflow
        savedTabs.removeAll()
        guard let location else { return nil }
        Self.opened.add(self)
        for session in scope?.sessions.values.filter(\.composerState.hasDraft) ?? [] {
            composerInputChanged(session)
        }
        for tabID in pendingTabDrafts.keys {
            inputChanged(tabID, session: nil)
        }
        let store = unsentTextStore
        return Task { [weak self] in
            let entries = await store.load(at: location, keeping: tabs)
            guard let self, isShown() else { return }
            for (tabID, entry) in entries {
                restoreUnsentText(entry, tabID: tabID, using: restore)
            }
        }
    }

    /// Runs on every keystroke, so it only marks the tab and restarts the pause.
    package func composerInputChanged(_ session: AgentTabSession) {
        // Teardown rearranges the queue. That is neither typing nor sending.
        guard let scope, !scope.isRetiring, scope.sessions[session.tabID] === session else { return }
        if session.composerState.hasDraft, AgentSessionPayloadBuilder.queuedDrafts(session) == nil {
            inputChanged(session.tabID, session: session)
        } else if changedTabs.removeValue(forKey: session.tabID) != nil || savedTabs.contains(session.tabID) {
            // Sent, cleared, or saved by the chat's own file, which is then the tab's only owner.
            record(nil, tabID: session.tabID)
        }
    }

    package func saveChangedInput() {
        pause?.cancel()
        for (tabID, changed) in changedTabs {
            if let session = scope?.sessions[tabID] ?? changed {
                record(session.composerState.unsentDraft, tabID: tabID)
            } else {
                let waiting = waitingInput[tabID]?.draft
                let draft = AgentQueuedDraft(
                    text: pendingTabDrafts[tabID] ?? "", attachments: waiting?.attachments ?? [],
                    tags: waiting?.tags ?? [], workflow: waiting?.workflowID.flatMap(workflow)
                )
                record(draft.hasInput ? draft : nil, tabID: tabID)
            }
        }
        changedTabs.removeAll()
    }

    /// Before the app quits.
    package static func saveAllUnsentText() async {
        opened.allObjects.forEach { $0.saveChangedInput() }
        await AgentUnsentTextStore.shared.flushAll()
    }

    /// Hands a newly opened tab what belongs to its restored text. This is not a change to the chat,
    /// so it neither marks the chat dirty nor saves it.
    package func moveWaitingInput(to session: AgentTabSession) {
        guard let entry = waitingInput.removeValue(forKey: session.tabID) else { return }
        _ = Self.restoreAttachments(session: session, attachments: entry.draft.attachments, taggedFiles: entry.draft.tags)
        if session.selectedWorkflow == nil { session.selectedWorkflow = entry.draft.workflowID.flatMap(workflow) }
        if entry.missingFiles > 0 {
            session.attachmentNotice = (UUID(), "Could not restore \(entry.missingFiles) attached file(s). Reattach them before sending.")
        }
    }

    private func inputChanged(_ tabID: UUID, session: AgentTabSession?) {
        guard location != nil else { return }
        changedTabs.updateValue(session, forKey: tabID)
        pause?.cancel()
        pause = Task {
            guard await (try? Task.sleep(for: typingPause)) != nil else { return }
            saveChangedInput()
        }
    }

    private func record(_ draft: AgentQueuedDraft?, tabID: UUID) {
        guard let location else { return }
        if draft == nil { savedTabs.remove(tabID) } else { savedTabs.insert(tabID) }
        unsentTextStore.record(draft, tabID: tabID, at: location)
    }

    private func hasInput(_ tabID: UUID) -> Bool {
        scope?.sessions[tabID]?.composerState.hasDraft ?? (pendingTabDrafts[tabID] != nil)
    }

    private func restoreUnsentText(
        _ entry: AgentUnsentTextStore.Entry, tabID: UUID, using restore: (UUID, String) -> Void
    ) {
        // A copy of text on screen in another window would outlive sending it there.
        guard !Self.opened.allObjects.contains(where: { $0 !== self && $0.isShown() && $0.hasInput(tabID) }) else { return }
        savedTabs.insert(tabID)
        let session = scope?.sessions[tabID]
        guard !hasInput(tabID), session.flatMap({ AgentSessionPayloadBuilder.queuedDrafts($0) }) == nil else {
            // Newer input, or the chat's own file, replaces the entry.
            if let session { composerInputChanged(session) }
            return
        }
        waitingInput[tabID] = entry
        if let session { moveWaitingInput(to: session) }
        let text = entry.draft.reviewText(selecting: entry.draft.workflowID.flatMap(workflow)?.id)
        if text.contains(where: { !$0.isWhitespace }) { restore(tabID, text) }
        if let session { scope?.presentation.bindingChanged(session) }
    }

    // MARK: - Recovery

    /// A dequeued turn can be refused after the scope has fenced new starts. Put it
    /// ahead of its still-queued siblings and leave the retiring editor untouched.
    @discardableResult
    package func recoverRetiringTurn(_ instruction: AgentRunPendingInstruction, for session: AgentTabSession) -> Bool {
        guard let scope, scope.isRetiring, scope.membership(of: session)?.isCurrent == true,
              let fence = instruction.stopFence, fence.binding == session.persistentSessionBindingIdentity,
              let draft = AgentQueuedDraft(instruction) else { return false }
        session.composerState.recoveredQueue.insert(draft, at: 0)
        session.isDirty = true
        return true
    }

    /// Keeps input returned from the queue in the chat's own file, with anything typed next to it.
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
        guard !peer.restore(), let scope, !scope.hasReleasedWriterClaims else { return }
        if !scope.isRetiring, scope.sessions[session.tabID] === session {
            restore(tabID: session.tabID, text: peer.text, message: "Restored a message from a closed window", strategy: .prependAlways)
            Self.preserveQueuedEditor(session)
            scope.persistence.scheduleSave(for: session)
        } else {
            session.composerState.recoveredQueue.insert(.init(text: peer.text, tags: [], workflow: nil), at: 0)
            session.isDirty = true
        }
    }

    /// Returns other windows' text to them and leaves the text this writer's own composer should get back.
    package func takeLocalDrafts(
        _ queued: [(draft: String, peer: AgentPeerInputOrigin?)], for session: AgentTabSession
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
                guard !peer.restore() else { continue }
                keptClosedWindowText = true
                local.append(peer.text)
            } else {
                local.append(item.draft)
            }
        }
        if keptClosedWindowText {
            // The caller's restore updates this saved editor.
            Self.preserveQueuedEditor(session)
            scope?.persistence.scheduleSave(for: session)
        }
        return local.reversed()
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
    ) -> [(draft: String, peer: AgentPeerInputOrigin?)] {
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
        if local.count == 1, all.count(where: { !$0.restorableDrafts.isEmpty }) == 1, let turn = turns.first,
           session.selectedWorkflow == nil, session.userWorkflowSelectionMutationGeneration == turn.workflowGeneration
        {
            session.selectedWorkflow = turn.workflow
            return local.flatMap(\.restorableDrafts)
        }
        return local.flatMap { instruction in
            guard let draft = AgentQueuedDraft(instruction) else { return instruction.restorableDrafts }
            return [(draft: draft.reviewText(selecting: nil), peer: nil)]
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

    package func text(for tabID: UUID) -> String {
        scope?.sessions[tabID]?.draftText ?? pendingTabDrafts[tabID] ?? ""
    }

    package func write(tabID: UUID, text: String) {
        if let scope, let session = scope.sessions[tabID] {
            let previous = session.draftText
            if previous != text {
                let editingRecovery = !session.composerState.recoveredQueue.isEmpty
                session.draftText = text
                if editingRecovery {
                    session.isDirty = true
                    scope.persistence.scheduleSave(for: session)
                }
            }
            scope.presentation.draftChanged(session, previousText: previous)
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingTabDrafts.removeValue(forKey: tabID)
            inputChanged(tabID, session: nil)
        } else {
            pendingTabDrafts[tabID] = text
            inputChanged(tabID, session: nil)
        }
    }

    @discardableResult
    package func restore(
        tabID: UUID,
        text: String,
        message: String,
        strategy: AgentDraftRestorationStrategy,
        operation: AgentComposerDraftRestorationOperation? = nil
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
        let restoredOperation = baseOperation.map { operation in
            AgentComposerDraftRestorationOperation(
                rejectedDraftText: operation.rejectedDraftText,
                draftTextBeforeRestoration: operation.draftTextBeforeRestoration,
                composedDraftText: operation.composedDraftText,
                fragments: operation.rejectedDraftText.isEmpty ? [] : ledger.append(tabID: tabID, text: operation.rejectedDraftText)
            )
        }
        write(tabID: tabID, text: restoredText)
        let event = AgentComposerDraftRestorationEvent(
            id: UUID(), tabID: tabID, text: restoredText, message: message,
            strategy: restoredStrategy, operation: restoredOperation
        )
        // A synchronous presentation observer may replace the tab while handling draftChanged.
        // Never deliver this originating restoration event to that replacement.
        if let scope, let receivingSession, scope.sessions[tabID] === receivingSession {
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
        ledger.markStoredDraft(tabID: tabID, through: pending.last?.sequence ?? sequence)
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
        // Joining other messages names the workflow in the text, as a returned queue does.
        let text = AgentQueuedDraft(text: item.text, tags: [], workflow: item.workflow).reviewText(selecting: nil)
        if !context.joinsReturnedMessages {
            // Another window gets its own typed text back, so nothing is lost with the row's workflow.
            guard item.workflow == nil || context.peer != nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        }
        if context.peer == nil, !context.joinsReturnedMessages {
            guard session.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  session.pendingFileAttachments.isEmpty, session.pendingTaggedFileAttachments.isEmpty,
                  !session.hasDraftIntake
            else { return false }
        }
        guard session.removeItem(at: index) != nil else { return false }
        session.pendingTurnRuntimeAnchors.removeAll { $0.userItemID == userItemID }
        session.isDirty = true
        if Self.restoreAttachments(
            session: session, attachments: item.attachments, taggedFiles: item.taggedFileAttachments
        ) {
            scope.presentation.bindingChanged(session)
        }
        for text in takeLocalDrafts([(draft: text, peer: context.peer)], for: session)
            where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            restore(tabID: session.tabID, text: text, message: message, strategy: .prependAlways)
        }
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        scope.persistence.scheduleSave(for: session)
        return true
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
