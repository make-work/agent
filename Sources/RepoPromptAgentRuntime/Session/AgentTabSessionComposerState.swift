import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Owned composer draft, workflow, and pending-attachment state for an `AgentTabSession`.
/// Kept explicitly separate from authoritative run/persistence/oversight state so `draftText`
/// keystrokes never emit session-level change signals; attachment setters signal explicitly.
@AgentSessionActor
package struct AgentTabSessionComposerState {
    package var hasDraft: Bool {
        !draftText.isEmpty || !pendingFileAttachments.isEmpty || !pendingTaggedFileAttachments.isEmpty || !recoveredQueue.isEmpty
    }

    /// What a restart would lose, or `nil` when there is nothing to keep.
    package var unsentDraft: AgentQueuedDraft? {
        let draft = AgentQueuedDraft(
            text: draftText, attachments: pendingFileAttachments, tags: pendingTaggedFileAttachments, workflow: selectedWorkflow
        )
        // A chosen workflow alone is not input the user would miss.
        return draft.isEmpty ? nil : draft
    }

    package var recoveredQueue: [AgentQueuedDraft] = []
    private var isRetiring = false

    /// A closing editor can still receive teardown callbacks. Keep its final save independent
    /// of later changes to ordinary draft text, tags and workflow selection.
    mutating func retire(with drafts: [AgentQueuedDraft]) {
        isRetiring = true
        recoveredQueue = drafts
    }

    package var draftText: String = "" {
        didSet {
            guard draftText != oldValue else { return }
            if draftText.isEmpty { returnedToChatID = nil }
            updateRecoveredDraft()
            draftMutationGeneration &+= 1
        }
    }

    /// The chat this draft came back to. Until it is sent or cleared, it stays with that chat, not with the tab.
    package var returnedToChatID: UUID?

    package private(set) var draftMutationGeneration: UInt64 = 0

    /// Selected workflow template for next message.
    package var selectedWorkflow: AgentWorkflowDefinition? {
        didSet {
            if selectedWorkflow?.id != oldValue?.id { updateRecoveredDraft() }
        }
    }

    package var userWorkflowSelectionMutationGeneration: UInt64 = 0

    /// Pending image and tagged-file attachments for the next user turn.
    package var pendingFileAttachments: [AgentFileAttachment] = [] {
        didSet {
            if pendingFileAttachments != oldValue { updateRecoveredDraft() }
        }
    }

    package var attachmentNotice: (id: UUID, message: String, generation: UInt64)?
    package var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] = [] {
        didSet {
            if pendingTaggedFileAttachments != oldValue { updateRecoveredDraft() }
        }
    }

    /// Editing a recovered draft replaces its original snapshots. A plain draft
    /// that was never queued does not opt in to transcript persistence.
    private mutating func updateRecoveredDraft() {
        guard !isRetiring, !recoveredQueue.isEmpty else { return }
        if draftText.isEmpty, pendingFileAttachments.isEmpty, pendingTaggedFileAttachments.isEmpty, selectedWorkflow == nil {
            recoveredQueue.removeAll()
        } else {
            recoveredQueue = [.init(text: draftText, attachments: pendingFileAttachments, tags: pendingTaggedFileAttachments, workflow: selectedWorkflow)]
        }
    }

    /// Queued messages on their way out. They have left the queue, and their row may not be there yet.
    package var dispatching: [AgentRunPendingInstruction] = []
    /// The provider has not yet reserved these.
    package var dispatchingFiles: [AgentFileAttachment] {
        dispatching.flatMap { $0.queuedTurn?.attachments ?? [] }
    }

    package mutating func endDispatch(_ id: UUID) {
        dispatching.removeAll { $0.queuedTurn?.id == id }
    }

    package var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] = []
    package var attachmentTurnState: AgentAttachmentTurnState = .idle
    /// `AgentSessions/attachments` of the workspace this turn was sent from, captured when its
    /// images are reserved so a mid-turn workspace switch cannot retain them elsewhere.
    package var attachmentRetentionPlacement: AgentSessionAttachmentPlacement?

    /// Ephemeral location intent for a new manual thread. Consumed on first send and never persisted.
    package var pendingInitialStartLocation: AgentInitialStartLocation = .local
    package var composerSubmissionToken = UUID()
}

@AgentSessionActor
package extension AgentTabSession {
    /// Draft text for input field.
    var draftText: String {
        get { composerState.draftText }
        set { composerState.draftText = newValue }
    }

    var draftMutationGeneration: UInt64 {
        composerState.draftMutationGeneration
    }

    /// Selected workflow template for next message.
    var selectedWorkflow: AgentWorkflowDefinition? {
        get { composerState.selectedWorkflow }
        set { composerState.selectedWorkflow = newValue }
    }

    var userWorkflowSelectionMutationGeneration: UInt64 {
        get { composerState.userWorkflowSelectionMutationGeneration }
        set { composerState.userWorkflowSelectionMutationGeneration = newValue }
    }

    /// Transient import failures belong to the draft's binding, including when its tab is offscreen.
    var attachmentNotice: (id: UUID, message: String)? {
        get {
            guard let notice = composerState.attachmentNotice, notice.generation == bindingTransitionGeneration else { return nil }
            return (notice.id, notice.message)
        }
        set {
            composerState.attachmentNotice = newValue.map { ($0.id, $0.message, bindingTransitionGeneration) }
            stateChangeSignal.send(())
        }
    }

    /// Pending image attachments for the next user turn.
    var pendingFileAttachments: [AgentFileAttachment] {
        get { composerState.pendingFileAttachments }
        set {
            composerState.pendingFileAttachments = newValue
            stateChangeSignal.send(())
        }
    }

    /// Pending tagged-file attachments for the next user turn.
    var pendingTaggedFileAttachments: [AgentTaggedFileAttachment] {
        get { composerState.pendingTaggedFileAttachments }
        set {
            composerState.pendingTaggedFileAttachments = newValue
            stateChangeSignal.send(())
        }
    }

    var attachmentsPendingProviderConsumptionCleanup: [AgentFileAttachment] {
        get { composerState.attachmentsPendingProviderConsumptionCleanup }
        set { composerState.attachmentsPendingProviderConsumptionCleanup = newValue }
    }

    var attachmentTurnState: AgentAttachmentTurnState {
        get { composerState.attachmentTurnState }
        set { composerState.attachmentTurnState = newValue }
    }

    var attachmentRetentionPlacement: AgentSessionAttachmentPlacement? {
        get { composerState.attachmentRetentionPlacement }
        set { composerState.attachmentRetentionPlacement = newValue }
    }

    var attachmentRetentionRoot: URL? {
        composerState.attachmentRetentionPlacement?.location.retainedRoot
    }

    var pendingInitialStartLocation: AgentInitialStartLocation {
        get { composerState.pendingInitialStartLocation }
        set { composerState.pendingInitialStartLocation = newValue }
    }

    func takeQueuedComposerInstruction(_ id: UUID) -> AgentRunPendingInstruction? {
        guard let index = pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }),
              pendingInstructions[index].stopFence?.binding == persistentSessionBindingIdentity else { return nil }
        return pendingInstructions.remove(at: index)
    }

    func beginQueuedComposerDispatch(_ instruction: AgentRunPendingInstruction) -> Bool {
        guard let id = instruction.queuedTurn?.id,
              let index = pendingInstructions.firstIndex(where: { $0.queuedTurn?.id == id }),
              instruction.stopFence?.permitsStart(of: self) == true else { return false }
        // Keep the saved copy until the message has its row or returns to the editor.
        composerState.dispatching.append(instruction)
        pendingInstructions.remove(at: index)
        return true
    }

    func requeueComposerDispatch(_ instruction: AgentRunPendingInstruction, id: UUID) {
        composerState.endDispatch(id)
        let firstQueued = pendingInstructions.firstIndex { $0.queuedTurn != nil }
        pendingInstructions.insert(instruction, at: firstQueued ?? pendingInstructions.endIndex)
    }

    func finishQueuedComposerDispatch(_ id: UUID, holdWaiting: () -> Bool) {
        composerState.endDispatch(id)
        if holdWaiting() { holdWaitingMessages() }
    }

    var composerSubmissionToken: UUID {
        get { composerState.composerSubmissionToken }
        set { composerState.composerSubmissionToken = newValue }
    }
}
