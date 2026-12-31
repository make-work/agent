import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore

struct AgentDraftRestorationProps: Equatable {
    let id: UUID
    let tabID: UUID
    let text: String
    let message: String
    let strategy: AgentModeRunService.DraftRestorationStrategy
    let operation: AgentComposerDraftRestorationOperation?

    init(_ event: AgentModeViewModel.DraftRestorationEvent) {
        id = event.id
        tabID = event.tabID
        text = event.text
        message = event.message
        strategy = event.strategy
        operation = event.operation
    }
}

struct AgentStagedSlashCommandProps: Equatable {
    enum Kind: Equatable {
        case codexGoal
    }

    enum GoalAction: String, Equatable {
        case setObjective
        case show
        case pause
        case resume
        case clear
    }

    let kind: Kind
    let displayText: String
    let action: GoalAction
    let selectedWorkflowName: String?
    let appliesSelectedWorkflowContext: Bool
}

struct OracleBackgroundCancelTarget: Equatable {
    let owner: OracleBackgroundInvocationRegistry.Owner
    let epoch: UUID
    weak var session: AgentTabSession?
    /// Value-based incarnation token used when constructed from a snapshot without retaining or
    /// referencing a live `AgentTabSession`.
    var sessionToken: UUID?
    var parentTerminalCommitID: UUID?

    init(
        owner: OracleBackgroundInvocationRegistry.Owner,
        epoch: UUID,
        session: AgentTabSession?,
        parentTerminalCommitID: UUID? = nil
    ) {
        self.owner = owner
        self.epoch = epoch
        self.session = session
        sessionToken = nil
        self.parentTerminalCommitID = parentTerminalCommitID
    }

    init(
        owner: OracleBackgroundInvocationRegistry.Owner,
        epoch: UUID,
        sessionToken: UUID,
        parentTerminalCommitID: UUID? = nil
    ) {
        self.owner = owner
        self.epoch = epoch
        session = nil
        self.sessionToken = sessionToken
        self.parentTerminalCommitID = parentTerminalCommitID
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.owner == rhs.owner,
              lhs.epoch == rhs.epoch,
              lhs.parentTerminalCommitID == rhs.parentTerminalCommitID
        else { return false }
        if lhs.sessionToken != nil || rhs.sessionToken != nil {
            return lhs.sessionToken == rhs.sessionToken
        }
        return lhs.session === rhs.session
    }
}

/// Immutable value snapshot of live session state consumed by composer projection.
/// Ready to be supplied directly by `AgentSessionDirectory`.
struct AgentComposerSessionSnapshot: Equatable {
    let tabID: UUID
    let selectedAgent: AgentProviderKind
    let selectedModelRaw: String
    let selectedReasoningEffortRaw: String?
    let runState: AgentSessionRunState
    let isMCPControlledOrOriginated: Bool
    let imageAttachmentNotice: AgentImageAttachmentNoticeProps?
    let pendingFileAttachments: [AgentFileAttachment]
    let pendingTaggedFileAttachments: [AgentTaggedFileAttachment]
    let permissionProfile: AgentProviderPermissionProfile
    let parentSessionID: UUID?
    let autoEditEnabled: Bool
    let draftText: String?
    let hasSelectedWorkflow: Bool
    let acpModelParameterSelections: [ACPModelParameterSelection]
    let bindingTransitionInProgress: Bool
    let isCodexComputerUseArmed: Bool
    let isCodexComputerUseBusy: Bool
    let hasComposerStartCancellation: Bool
    let operationAdmissionFailureMessage: String?
    let isPreparingInitialWorktree: Bool
    let isChangingExecutionLocation: Bool
    let isOwnedByCurrentViewModel: Bool
    let claudeEffortLevel: ClaudeCodeEffortLevel?
    let canQueueWhileRunning: Bool
    var returnMustWait: Bool = false
    let queuedMessages: [AgentQueuedComposerMessageProps]
    var shownPick: AgentShownProviderPick?
}

/// A locally admitted message waiting for session preparation, not yet provider-dispatched.
/// Kept out of chatItems so it cannot be persisted as sent.
struct AgentComposerPendingSubmission: Equatable, Identifiable {
    let id: UUID
    let sourceTabID: UUID
    var destinationTabID: UUID
    let text: String
    var manualPresenceGeneration: UInt64?
}

struct AgentComposerSubmissionLatch {
    struct CompletionEffects: Equatable {
        let matchedAttempt: Bool
        let shouldClearInput: Bool
        let blockedMessage: String?

        static let stale = CompletionEffects(
            matchedAttempt: false,
            shouldClearInput: false,
            blockedMessage: nil
        )
    }

    private(set) var activeAttemptsByTabID: [UUID: AgentComposerSubmitAttempt] = [:]
    private(set) var inputRevision: UInt64 = 0
    private(set) var noticeRevision: UInt64 = 0

    func isLatched(for tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return activeAttemptsByTabID[tabID] != nil
    }

    func activeAttemptID(for tabID: UUID?) -> UUID? {
        guard let tabID else { return nil }
        return activeAttemptsByTabID[tabID]?.id
    }

    mutating func advanceInputRevision() {
        inputRevision &+= 1
    }

    mutating func advanceNoticeRevision() {
        noticeRevision &+= 1
    }

    mutating func begin(
        target: AgentComposerSubmitTarget,
        rawDraftSnapshot: String,
        attemptID: UUID = UUID()
    ) -> AgentComposerSubmitAttempt? {
        guard activeAttemptsByTabID[target.tabID] == nil else { return nil }
        let attempt = AgentComposerSubmitAttempt(
            id: attemptID,
            target: target,
            inputRevision: inputRevision,
            noticeRevision: noticeRevision,
            rawDraftSnapshot: rawDraftSnapshot
        )
        activeAttemptsByTabID[target.tabID] = attempt
        return attempt
    }

    @discardableResult
    mutating func cancel(_ attempt: AgentComposerSubmitAttempt) -> Bool {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else { return false }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)
        return true
    }

    mutating func complete(
        _ attempt: AgentComposerSubmitAttempt,
        result: AgentModeViewModel.UserTurnSubmissionResult,
        currentTabID: UUID?,
        currentRawDraft: String
    ) -> CompletionEffects {
        guard activeAttemptsByTabID[attempt.sourceTabID]?.id == attempt.id else {
            return .stale
        }
        activeAttemptsByTabID.removeValue(forKey: attempt.sourceTabID)

        let inputStillMatches = currentTabID == attempt.sourceTabID
            && inputRevision == attempt.inputRevision
            && currentRawDraft == attempt.rawDraftSnapshot
        switch result {
        case .submitted:
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: inputStillMatches,
                blockedMessage: nil
            )
        case let .blocked(message):
            let mayPublishNotice = inputStillMatches && noticeRevision == attempt.noticeRevision
            return CompletionEffects(
                matchedAttempt: true,
                shouldClearInput: false,
                blockedMessage: mayPublishNotice ? message : nil
            )
        }
    }
}

struct AgentComposerModelParameterControlProps: Equatable, Identifiable {
    let providerID: ACPProviderID
    let kind: ACPModelParameterKind
    let baseModelRaw: String
    let configID: String
    let displayName: String
    let selectedValueRaw: String
    var savedValueRaw: String?
    let selectedDisplayName: String
    let choices: [ACPModelParameterChoice]
    /// OpenCode only: the demand-scoped discovery key this control's metadata came from. The
    /// setter rejects a click whose key is missing or no longer matches the current target, so a
    /// stale menu can never retarget a selection to a different workspace/model. Cursor leaves
    /// this nil (its catalogue is static and needs no demand-scoped authority).
    let openCodeDiscoveryKey: OpenCodeACPModelParameterKey?

    var id: String {
        "\(kind.rawValue):\(configID)"
    }

    var accessibilityLabel: String {
        displayName
    }

    var isSavedValueUnavailable: Bool {
        (providerID == .openCode || providerID == .cursor) && !choices.contains { $0.rawValue == selectedValueRaw }
    }

    var tooltip: String {
        isSavedValueUnavailable
            ? "Saved \(displayName) value ‘\(selectedValueRaw)’ is not currently advertised. Choose a supported value before running."
            : displayName
    }

    var accessibilityValue: String {
        isSavedValueUnavailable ? "\(selectedDisplayName), unavailable" : selectedDisplayName
    }
}

struct AgentComputerUseComposerProps: Equatable {
    let isVisible: Bool
    let isOn: Bool
    let isBusy: Bool
    static let hidden = Self(isVisible: false, isOn: false, isBusy: false)
}

extension AgentTabSession {
    var imageAttachmentNotice: AgentImageAttachmentNoticeProps? {
        attachmentNotice.map { .init(id: $0.id, tabID: tabID, message: $0.message) }
    }
}

/// A one-shot composer notice explaining why files could not be attached.
struct AgentImageAttachmentNoticeProps: Equatable {
    let id: UUID
    let tabID: UUID
    let message: String
}

/// Compact display model for one user-queued composer message shown above the editor.
struct AgentQueuedComposerMessageProps: Equatable, Identifiable {
    let id: UUID
    let displayText: String
    let attachmentCount: Int
    let taggedFileCount: Int
    let workflowName: String?
    let isReserved: Bool
    let canPromoteNow: Bool
    let sendsWhenReady: Bool
    var isSending = false
}

struct AgentComposerProps: Equatable {
    enum ManualEffortControl: Equatable {
        case codex
        case claude
    }

    var manualEffortControl: ManualEffortControl? {
        guard hasAvailableAgentProviders else { return nil }
        if selectedAgent == .codexExec { return .codex }
        if selectedAgent.usesClaudeTooling, providerControls?.claudeTools != nil { return .claude }
        return nil
    }

    var computerUse: AgentComputerUseComposerProps = .hidden
    var imageAttachmentNotice: AgentImageAttachmentNoticeProps?
    var submitDisabledReason: String?
    let currentTabID: UUID?
    let submitTarget: AgentComposerSubmitTarget?
    let attachments: AgentAttachmentStripSnapshot
    let runState: AgentSessionRunState
    let cancelTarget: AgentRunCancelTarget?
    let backgroundCancelTarget: OracleBackgroundCancelTarget?
    let isAgentBusy: Bool
    let isWaitingForInstruction: Bool
    let canUseLinkedAgentSession: Bool
    let isCurrentTabMCPControlled: Bool
    let areModelControlsDisabled: Bool
    let providerControls: AgentProviderControlsBinding?
    let isCodexRunActive: Bool
    let hasAvailableAgentProviders: Bool
    let canSendWithCurrentProvider: Bool
    let unavailableSelectedAgentMessage: String?
    let selectedAgent: AgentProviderKind
    var selectedModelRaw: String
    var selectedModelDisplayName: String
    var selectedReasoningEffortRaw: String?
    var selectedReasoningEffortDisplayName: String
    var acpModelParameterControls: [AgentComposerModelParameterControlProps]
    let availableAgents: [AgentProviderKind]
    let autoEditEnabled: Bool
    let stagedSlashCommand: AgentStagedSlashCommandProps?
    let draftRestorationEvent: AgentDraftRestorationProps?
    let fileTagLookupContextIdentity: AgentWorkspaceLookupContextIdentity
    var draftText: String?
    var draftReplacementSequence: UInt64 = 0
    var canQueueWhileRunning: Bool = false
    var returnMustWait: Bool = false
    var hasSelectedWorkflow: Bool = false
    var queuedMessages: [AgentQueuedComposerMessageProps] = []
    var shownPick: AgentShownProviderPick?
    var shownPickModelDisplayName: String?

    /// The picker shows a new choice at once. Everything else follows the provider that is selected.
    var shownAgent: AgentProviderKind {
        shownPick?.agent ?? selectedAgent
    }

    var shownModelRaw: String {
        shownPick?.modelRaw ?? selectedModelRaw
    }

    var shownModelDisplayName: String {
        shownPickModelDisplayName ?? selectedModelDisplayName
    }

    func backgroundStopTarget(inputText: String) -> OracleBackgroundCancelTarget? {
        guard cancelTarget == nil,
              inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !attachments.hasAttachments, !attachments.hasTaggedFiles, stagedSlashCommand == nil
        else { return nil }
        return backgroundCancelTarget
    }

    static let empty = AgentComposerProps(
        currentTabID: nil,
        submitTarget: nil,
        attachments: AgentAttachmentStripSnapshot(
            attachments: [],
            taggedFileAttachments: []
        ),
        runState: .idle,
        cancelTarget: nil,
        backgroundCancelTarget: nil,
        isAgentBusy: false,
        isWaitingForInstruction: false,
        canUseLinkedAgentSession: false,
        isCurrentTabMCPControlled: false,
        areModelControlsDisabled: false,
        providerControls: nil,
        isCodexRunActive: false,
        hasAvailableAgentProviders: false,
        canSendWithCurrentProvider: false,
        unavailableSelectedAgentMessage: nil,
        selectedAgent: .claudeCode,
        selectedModelRaw: AgentModel.defaultModel.rawValue,
        selectedModelDisplayName: AgentModel.defaultModel.displayName,
        selectedReasoningEffortRaw: nil,
        selectedReasoningEffortDisplayName: "",
        acpModelParameterControls: [],
        availableAgents: [],
        autoEditEnabled: ApplyEditsApprovalStore.globalDefaultAutoEditEnabled(),
        stagedSlashCommand: nil,
        draftRestorationEvent: nil,
        fileTagLookupContextIdentity: AgentWorkspaceLookupContextSource(
            activeAgentSessionID: nil,
            worktreeBindings: []
        ).identity
    )
}
