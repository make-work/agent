import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Restart recovery contains only local input, never expanded provider instructions.
package struct AgentQueuedDraft: Codable, Equatable {
    package let text: String
    package private(set) var attachments: [AgentFileAttachment]
    package let tags: [AgentTaggedFileAttachment]
    package let workflowID: String?
    package let workflowName: String?
    /// The queued or sent message this is a copy of. The chat's file and the unsent-text file can both hold one.
    /// Without it, this is what the composer itself holds.
    package var queuedID: UUID?
    /// A restart returns this waiting message to the editor and explains why it is there.
    package var pendingAgentsMapMessage: Bool?

    /// The same input, whichever file it came from.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.attachments == rhs.attachments && lhs.tags == rhs.tags
            && lhs.workflowID == rhs.workflowID && lhs.workflowName == rhs.workflowName
    }

    package init(
        text: String, attachments: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, queuedID: UUID? = nil
    ) {
        self.queuedID = queuedID
        self.text = text
        self.attachments = attachments
        self.tags = tags
        workflowID = workflow?.id
        workflowName = workflow?.displayName
    }

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = try values.decode(String.self, forKey: .text)
        attachments = try values.decodeIfPresent([AgentFileAttachment].self, forKey: .attachments) ?? []
        tags = try values.decode([AgentTaggedFileAttachment].self, forKey: .tags)
        workflowID = try values.decodeIfPresent(String.self, forKey: .workflowID)
        workflowName = try values.decodeIfPresent(String.self, forKey: .workflowName)
        queuedID = try values.decodeIfPresent(UUID.self, forKey: .queuedID)
        pendingAgentsMapMessage = try values.decodeIfPresent(Bool.self, forKey: .pendingAgentsMapMessage)
    }

    package var isEmpty: Bool {
        !text.contains { !$0.isWhitespace } && attachments.isEmpty && tags.isEmpty
    }

    /// Persisted paths cannot grant access to files outside the intake directory.
    package static func unavailableFiles(_ files: [AgentFileAttachment]) -> Set<UUID> {
        guard !files.isEmpty else { return [] }
        let root = AgentAttachmentStore.managedStorageRootURL(for: FileManager.default.temporaryDirectory).resolvingSymlinksInPath()
        let store = AgentAttachmentStore()
        return Set(files.compactMap { file -> UUID? in
            guard case let .localFile(path) = file.source else { return nil }
            let url = URL(fileURLWithPath: path)
            guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
                  (try? store.admit(sourceURL: url)) != nil else { return file.id }
            return nil
        })
    }

    package mutating func removeUnavailableFiles(_ ids: Set<UUID>) {
        attachments.removeAll { ids.contains($0.id) }
    }

    /// One editor can select one workflow. Keep any others visible for manual
    /// review without persisting or expanding their private templates.
    package func reviewText(selecting selectedID: String?) -> String {
        guard let workflowID, workflowID != selectedID else { return text }
        let label = "Workflow “\(workflowName ?? workflowID)”"
        return text.isEmpty ? label : label + "\n" + text
    }

    package init?(_ instruction: AgentRunPendingInstruction) {
        guard let turn = instruction.queuedTurn, let raw = instruction.localDraftText else { return nil }
        self.init(text: raw, attachments: turn.attachments, tags: turn.tags, workflow: turn.workflow)
        queuedID = turn.id
    }
}

/// A message going back, and the other window that typed it, if any.
package typealias AgentReturnedInput = (draft: AgentQueuedDraft, peer: AgentPeerInputOrigin?)

/// A message sent during a run that its provider does not have yet.
package protocol AgentSteeringInput {
    var draftText: String { get }
    var attachments: [AgentFileAttachment] { get }
    var taggedFileAttachments: [AgentTaggedFileAttachment] { get }
    var optimisticUserItemID: UUID? { get }
    var peerOrigin: AgentPeerInputOrigin? { get }
}

package extension AgentSteeringInput {
    var returnedInput: AgentReturnedInput {
        let draft = AgentQueuedDraft(
            text: draftText, attachments: attachments, tags: taggedFileAttachments, workflow: nil, queuedID: optimisticUserItemID ?? UUID()
        )
        return (draft: draft, peer: peerOrigin)
    }
}

extension AgentTabSession.ACPSteeringInstruction: AgentSteeringInput {}
extension AgentTabSession.ClaudeSteeringInstruction: AgentSteeringInput {}
extension CodexTurnRuntimeState.FallbackQueueEntry: AgentSteeringInput {}

package extension AgentChatItem {
    var agentsMapDraft: AgentQueuedDraft? {
        guard crossSessionAttribution == nil,
              externalInputMetadata?.origin == .agentsMap || externalInputMetadata?.origin == .connectedAgentsMap
        else { return nil }
        var draft = AgentQueuedDraft(text: text, attachments: attachments, tags: taggedFileAttachments, workflow: nil, queuedID: id)
        draft.pendingAgentsMapMessage = true
        return draft
    }

    /// What goes back to the composer when this message was not sent. The row leaves out a skill's
    /// command, and says how many files were sent when nothing was typed.
    func returnedText(typed: String?) -> String {
        let hasFiles = !attachments.isEmpty || !taggedFileAttachments.isEmpty
        // A detached phone upload has no composer snapshot. Its row keeps the provider frame.
        let text = if let typed, !typed.isEmpty || hasFiles {
            typed
        } else if !attachments.isEmpty {
            AgentMCPResidentTaskEnvelope.displayText(self.text, origin: userInputOrigin, attribution: crossSessionAttribution)
        } else {
            self.text
        }
        // The workflow is named in the text, except a slash skill, which the text already calls.
        return workflow?.displayName.hasPrefix("/") == true
            ? text : AgentQueuedDraft(text: text, tags: [], workflow: workflow).reviewText(selecting: nil)
    }
}

/// Only explicit local queue entries are editable. Ordinary follow-ups already own a transcript row.
package struct AgentQueuedComposerTurn: Equatable {
    package enum Delivery {
        case steerWhenReady, afterTurn
    }

    package let id: UUID
    package var delivery: Delivery
    package let displayText: String
    package let attachments: [AgentFileAttachment]
    package let tags: [AgentTaggedFileAttachment]
    package let workflow: AgentWorkflowDefinition?
    package let workflowGeneration: UInt64

    @AgentSessionActor
    package func restorationText(for session: AgentTabSession, draft: String) -> String {
        let canRestore = session.selectedWorkflow == nil && session.userWorkflowSelectionMutationGeneration == workflowGeneration
        return AgentQueuedDraft(text: draft, tags: tags, workflow: workflow).reviewText(selecting: canRestore ? workflow?.id : nil)
    }

    package init(
        displayText: String, attachments: [AgentFileAttachment] = [], tags: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, workflowGeneration: UInt64, delivery: Delivery = .afterTurn
    ) {
        id = UUID()
        self.delivery = delivery
        self.displayText = displayText
        self.attachments = attachments
        self.tags = tags
        self.workflow = workflow
        self.workflowGeneration = workflowGeneration
    }
}

/// A provider follow-up and its separately typed, locally restorable draft. Provider text
/// may mix local and managed ACP steering; its contents never establish draft authorship.
package struct AgentRunPendingInstruction: Equatable, ExpressibleByStringLiteral {
    /// Keep each producer's authority separate so revocation can remove only its segment.
    package struct ACPManagedFollowUpContext {
        package let segments: [AgentTabSession.ACPSteeringInstruction]
        package init(segments: [AgentTabSession.ACPSteeringInstruction]) {
            self.segments = segments
        }
    }

    package let acpManagedContext: ACPManagedFollowUpContext?
    package var queuedTurn: AgentQueuedComposerTurn?
    package let providerText: String
    package let localDraftText: String?
    /// Retains the producer's original Stop generation across terminal follow-up handoffs.
    package let stopFence: AgentRunStartStopFence?
    package var skipsSlashExpansion: Bool
    package var peerOrigin: AgentPeerInputOrigin?
    /// The row that already shows this message.
    package var rowID: UUID?

    package init(
        providerText: String, localDraftText: String?, stopFence: AgentRunStartStopFence? = nil,
        skipsSlashExpansion: Bool = false, queuedTurn: AgentQueuedComposerTurn? = nil,
        acpManagedContext: ACPManagedFollowUpContext? = nil
    ) {
        self.queuedTurn = queuedTurn
        self.acpManagedContext = acpManagedContext
        self.providerText = providerText
        self.localDraftText = localDraftText
        self.stopFence = stopFence
        self.skipsSlashExpansion = skipsSlashExpansion
    }

    package func isHeld(in messages: Set<UUID>) -> Bool {
        queuedTurn.map { messages.contains($0.id) } == true
    }

    /// Typed rollovers and queued composer turns require their own admission and recovery.
    package var canDeliverThroughInstructionWait: Bool {
        queuedTurn == nil && acpManagedContext == nil
    }

    package var followUpAttachments: [AgentFileAttachment] {
        queuedTurn?.attachments ?? acpManagedContext?.segments.flatMap(\.attachments) ?? []
    }

    package var followUpTags: [AgentTaggedFileAttachment] {
        if let queuedTurn { return queuedTurn.tags }
        return acpManagedContext?.segments.flatMap { $0.providerTaggedFileAttachments ?? $0.taggedFileAttachments } ?? []
    }

    /// Files and tags are input on their own; a steer needs no text.
    package var hasProviderInput: Bool {
        !providerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !followUpAttachments.isEmpty || !followUpTags.isEmpty
    }

    package var followUpOptions: AgentDirectRunStartOptions {
        .init(
            skipsSlashExpansion: skipsSlashExpansion, stopFence: stopFence,
            initialUserItemID: queuedTurn?.id, restorationDraftText: queuedTurn == nil ? nil : localDraftText,
            requiresCompleteTaggedFiles: !followUpTags.isEmpty
        )
    }

    package func retainingStopFence(_ fence: AgentRunStartStopFence) -> Self {
        var copy = Self(
            providerText: providerText, localDraftText: localDraftText, stopFence: fence, skipsSlashExpansion: skipsSlashExpansion,
            queuedTurn: queuedTurn, acpManagedContext: acpManagedContext
        )
        copy.peerOrigin = peerOrigin
        copy.rowID = rowID
        return copy
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.providerText == rhs.providerText && lhs.localDraftText == rhs.localDraftText
            && lhs.stopFence == rhs.stopFence && lhs.skipsSlashExpansion == rhs.skipsSlashExpansion
            && lhs.queuedTurn == rhs.queuedTurn
            && lhs.acpManagedContext?.segments.map(\.id) == rhs.acpManagedContext?.segments.map(\.id)
    }

    package init(stringLiteral value: String) {
        self.init(providerText: value, localDraftText: value)
    }

    package static func providerOnly(_ text: String) -> Self {
        Self(providerText: text, localDraftText: nil)
    }
}

@AgentSessionActor
package extension AgentRunPendingInstruction {
    var localACPSegments: [AgentTabSession.ACPSteeringInstruction] {
        acpManagedContext?.segments.filter { $0.managed == nil && $0.runtimeInputAdmission?.ownsCleanup() != false } ?? []
    }

    /// The unsent messages in here.
    var restorableDrafts: [AgentReturnedInput] {
        guard acpManagedContext != nil else {
            return localDraftText.map { [(draft: .init(text: $0, tags: [], workflow: nil, queuedID: rowID ?? UUID()), peer: peerOrigin)] } ?? []
        }
        return localACPSegments.map(\.returnedInput).filter { !$0.draft.isEmpty }
    }
}
