import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

/// Exact-object-bound capabilities used by the terminal settlement spine.
///
/// This value carries no concrete app session class and performs no lookup by
/// `tabID`. The app host partially applies its exact session at the
/// run/settlement edge, while the terminal barrier operates only on this
/// capability surface and `AgentRunAttemptLifecycle`. Attachment finalization
/// is expressed in provider-neutral domain command vocabulary; the bound app
/// hook remains the attachment persistence authority that applies it.
@AgentSessionActor
package struct AgentRunTerminalSessionBinding {
    package struct Hooks {
        package var flushQuietToolObservations: (@AgentSessionActor () async -> Bool)?
        package var quietToolObservationsAreComplete: AgentDispatchCondition = { true }
        var sealQuietCheckIn: @AgentSessionActor (AgentRunOwnership, AgentSessionRunState, Bool, Bool) -> Void = { _, _, _, _ in }
        let flushPendingAssistantDelta: @AgentSessionActor () -> Void
        let finalizeStreamingItems: @AgentSessionActor () -> Void
        let finalizePendingToolCalls: @AgentSessionActor (AgentSessionRunState) -> Void
        let finalizeNonCodexTurnUsage: @AgentSessionActor () -> Void
        let cancelPendingInteractions: @AgentSessionActor (_ reviewReason: String) -> Void
        let finalizeAttachments: @AgentSessionActor (UUID?, DomainAgentRunAttachmentTurnDisposition) -> Void
        let setAgentRunInactive: @AgentSessionActor () -> Void
        let prepareTerminalPublication: @AgentSessionActor () -> Void
        let makeTerminalPublicationEnvelope: @AgentSessionActor (
            AgentRunOwnership,
            AgentSessionRunState,
            UUID?,
            DomainAgentRunSnapshot.FailureReason?
        ) -> AgentRunTerminalPublicationEnvelope?
        let updateBindings: @AgentSessionActor () -> Void
        let notifyAgentTurnComplete: @AgentSessionActor () -> Void
        /// Defaulted so bindings built by test doubles that predate failure notifications compile.
        var notifyAgentTurnFailed: @AgentSessionActor (_ errorText: String?) -> Void = { _ in }
        let scheduleSave: @AgentSessionActor () -> Void
        let publishTerminalCommit: @AgentSessionActor (
            AgentRunTerminalCommitRevision,
            AgentRunEpochTransitionKind?
        ) async -> AgentRunTerminalPublicationResult
        /// Domain publication can finish after a local rebind. Its committed result is not
        /// permission to consume or dispatch work on that different incarnation.
        var permitsTerminalSuccessor: @AgentSessionActor (AgentRunTerminalCommitRevision, AgentRunTerminalPublicationResult) -> Bool = { _, _ in true }
        /// An already arriving provider turn can keep the accepted queue intact until it finishes.
        package var deferQueuedFollowUp: @AgentSessionActor (AgentRunTerminalCommitRevision) -> Bool = { _ in false }
        /// The queue waits for another provider, so this turn's end must not start it.
        var holdsFollowUps: AgentDispatchCondition = { false }
        let startFollowUpRun: @AgentSessionActor (AgentRunPendingInstruction) -> Void
        /// Post-publication, post-successor terminal observation; provider work must be deferred.
        var onSelfCompactTerminalSettled: @AgentSessionActor (
            AgentRunTerminalCommitRevision,
            AgentRunTerminalPublicationResult,
            @escaping AgentDispatchCondition
        ) -> Void = { _, _, _ in }

        package init(
            flushQuietToolObservations: (@AgentSessionActor () async -> Bool)? = nil,
            quietToolObservationsAreComplete: @escaping AgentDispatchCondition = { true },
            sealQuietCheckIn: @escaping @AgentSessionActor (AgentRunOwnership, AgentSessionRunState, Bool, Bool) -> Void = { _, _, _, _ in },
            flushPendingAssistantDelta: @escaping @AgentSessionActor () -> Void,
            finalizeStreamingItems: @escaping @AgentSessionActor () -> Void,
            finalizePendingToolCalls: @escaping @AgentSessionActor (AgentSessionRunState) -> Void,
            finalizeNonCodexTurnUsage: @escaping @AgentSessionActor () -> Void,
            cancelPendingInteractions: @escaping @AgentSessionActor (_ reviewReason: String) -> Void,
            finalizeAttachments: @escaping @AgentSessionActor (UUID?, DomainAgentRunAttachmentTurnDisposition) -> Void,
            setAgentRunInactive: @escaping @AgentSessionActor () -> Void,
            prepareTerminalPublication: @escaping @AgentSessionActor () -> Void,
            makeTerminalPublicationEnvelope: @escaping @AgentSessionActor (
                AgentRunOwnership,
                AgentSessionRunState,
                UUID?,
                DomainAgentRunSnapshot.FailureReason?
            ) -> AgentRunTerminalPublicationEnvelope?,
            updateBindings: @escaping @AgentSessionActor () -> Void,
            notifyAgentTurnComplete: @escaping @AgentSessionActor () -> Void,
            notifyAgentTurnFailed: @escaping @AgentSessionActor (_ errorText: String?) -> Void = { _ in },
            scheduleSave: @escaping @AgentSessionActor () -> Void,
            publishTerminalCommit: @escaping @AgentSessionActor (
                AgentRunTerminalCommitRevision,
                AgentRunEpochTransitionKind?
            ) async -> AgentRunTerminalPublicationResult,
            permitsTerminalSuccessor: @escaping @AgentSessionActor (AgentRunTerminalCommitRevision, AgentRunTerminalPublicationResult) -> Bool = { _, _ in true },
            startFollowUpRun: @escaping @AgentSessionActor (AgentRunPendingInstruction) -> Void,
            onSelfCompactTerminalSettled: @escaping @AgentSessionActor (
                AgentRunTerminalCommitRevision,
                AgentRunTerminalPublicationResult,
                @escaping AgentDispatchCondition
            ) -> Void = { _, _, _ in }
        ) {
            self.flushQuietToolObservations = flushQuietToolObservations
            self.quietToolObservationsAreComplete = quietToolObservationsAreComplete
            self.sealQuietCheckIn = sealQuietCheckIn
            self.flushPendingAssistantDelta = flushPendingAssistantDelta
            self.finalizeStreamingItems = finalizeStreamingItems
            self.finalizePendingToolCalls = finalizePendingToolCalls
            self.finalizeNonCodexTurnUsage = finalizeNonCodexTurnUsage
            self.cancelPendingInteractions = cancelPendingInteractions
            self.finalizeAttachments = finalizeAttachments
            self.setAgentRunInactive = setAgentRunInactive
            self.prepareTerminalPublication = prepareTerminalPublication
            self.makeTerminalPublicationEnvelope = makeTerminalPublicationEnvelope
            self.updateBindings = updateBindings
            self.notifyAgentTurnComplete = notifyAgentTurnComplete
            self.notifyAgentTurnFailed = notifyAgentTurnFailed
            self.scheduleSave = scheduleSave
            self.publishTerminalCommit = publishTerminalCommit
            self.permitsTerminalSuccessor = permitsTerminalSuccessor
            self.startFollowUpRun = startFollowUpRun
            self.onSelfCompactTerminalSettled = onSelfCompactTerminalSettled
        }
    }

    let tabID: UUID
    let lifecycle: AgentRunAttemptLifecycle
    package var hooks: Hooks

    private let ownershipValidator: @AgentSessionActor (AgentRunOwnership, UUID?) -> Bool
    private let providerDrainGenerationProvider: @AgentSessionActor () -> UInt64
    private let terminalTurnIDProvider: @AgentSessionActor () -> UUID?
    private let queuedFollowUpProvider: @AgentSessionActor () -> AgentRunPendingInstruction?
    private let followUpPendingSetter: @AgentSessionActor (Bool) -> Void
    private let firstQueuedFollowUpRemover: @AgentSessionActor () -> AgentRunPendingInstruction?
    private let preservesStaleQueuedInput: AgentDispatchCondition
    private let errorAppender: @AgentSessionActor (String) -> Void
    private let activeStateFinisher: @AgentSessionActor (AgentRunOwnership, AgentSessionRunState, String) -> Void
    private let processRunIdentityRetainer: @AgentSessionActor (UUID, UUID) -> Void
    private let sourceItemsRevisionProvider: @AgentSessionActor () -> Int
    private let assistantDeltaFlushGenerationProvider: @AgentSessionActor () -> UInt64
    private let latestFailureTextProvider: @AgentSessionActor () -> String?

    package init(
        tabID: UUID,
        lifecycle: AgentRunAttemptLifecycle,
        hooks: Hooks,
        validatesOwnership: @escaping @AgentSessionActor (AgentRunOwnership, UUID?) -> Bool,
        providerDrainGeneration: @escaping @AgentSessionActor () -> UInt64,
        terminalTurnID: @escaping @AgentSessionActor () -> UUID?,
        queuedFollowUp: @escaping @AgentSessionActor () -> AgentRunPendingInstruction?,
        setFollowUpPending: @escaping @AgentSessionActor (Bool) -> Void,
        removeFirstQueuedFollowUp: @escaping @AgentSessionActor () -> AgentRunPendingInstruction?,
        preservesStaleQueuedInput: @escaping AgentDispatchCondition = { false },
        appendError: @escaping @AgentSessionActor (String) -> Void,
        finishActiveState: @escaping @AgentSessionActor (AgentRunOwnership, AgentSessionRunState, String) -> Void,
        retainProcessRunIdentity: @escaping @AgentSessionActor (UUID, UUID) -> Void,
        sourceItemsRevision: @escaping @AgentSessionActor () -> Int,
        assistantDeltaFlushGeneration: @escaping @AgentSessionActor () -> UInt64,
        latestFailureText: @escaping @AgentSessionActor () -> String?
    ) {
        self.tabID = tabID
        self.lifecycle = lifecycle
        self.hooks = hooks
        ownershipValidator = validatesOwnership
        providerDrainGenerationProvider = providerDrainGeneration
        terminalTurnIDProvider = terminalTurnID
        queuedFollowUpProvider = queuedFollowUp
        followUpPendingSetter = setFollowUpPending
        firstQueuedFollowUpRemover = removeFirstQueuedFollowUp
        self.preservesStaleQueuedInput = preservesStaleQueuedInput
        errorAppender = appendError
        activeStateFinisher = finishActiveState
        processRunIdentityRetainer = retainProcessRunIdentity
        sourceItemsRevisionProvider = sourceItemsRevision
        assistantDeltaFlushGenerationProvider = assistantDeltaFlushGeneration
        latestFailureTextProvider = latestFailureText
    }

    func validatesOwnership(_ ownership: AgentRunOwnership, expectedRunID: UUID?) -> Bool {
        ownershipValidator(ownership, expectedRunID)
    }

    var providerDrainGeneration: UInt64 {
        providerDrainGenerationProvider()
    }

    var terminalTurnID: UUID? {
        terminalTurnIDProvider()
    }

    var queuedFollowUp: AgentRunPendingInstruction? {
        queuedFollowUpProvider()
    }

    func setFollowUpPending(_ pending: Bool) {
        followUpPendingSetter(pending)
    }

    /// A queued composer turn has no transcript row to fall back to. Keep it
    /// editable if publication loses authority before committing a successor.
    func discardStaleFollowUp() {
        if !preservesStaleQueuedInput() { _ = firstQueuedFollowUpRemover() }
    }

    @discardableResult
    func removeFirstQueuedFollowUp() -> AgentRunPendingInstruction? {
        firstQueuedFollowUpRemover()
    }

    func appendError(_ text: String) {
        errorAppender(text)
    }

    func finishActiveState(
        ownership: AgentRunOwnership,
        terminalState: AgentSessionRunState,
        source: String
    ) {
        activeStateFinisher(ownership, terminalState, source)
    }

    func retainProcessRunIdentity(_ runID: UUID, terminalTurnID: UUID) {
        processRunIdentityRetainer(runID, terminalTurnID)
    }

    var sourceItemsRevision: Int {
        sourceItemsRevisionProvider()
    }

    var assistantDeltaFlushGeneration: UInt64 {
        assistantDeltaFlushGenerationProvider()
    }

    var latestFailureText: String? {
        latestFailureTextProvider()
    }
}
