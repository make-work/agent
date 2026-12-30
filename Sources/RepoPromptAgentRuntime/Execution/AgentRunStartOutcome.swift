import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAIContracts
import RepoPromptDomainRuntime

// MARK: - Provider control commands

/// A provider-native maintenance command that RepoPrompt itself constructs, bound to the exact
/// provider conversation it was admitted for.
///
/// The provider-bound text is fixed here and never derived from caller input, so an overseer can ask
/// for a compaction without any sender-controlled string ever reaching a provider as a command. The
/// conversation binding travels with the command because run preparation can suspend after the
/// admitting transaction's last fence; the runtime re-proves it at its own send boundary.
package struct AgentProviderControlCommand: Equatable {
    package enum Kind: String, Equatable {
        case compact
    }

    package let kind: Kind
    /// The exact app-session binding the command was admitted for. Every rebind — including one to
    /// the same session UUID — installs a new identity, so any rebind refuses the command.
    package let expectedBinding: AgentPersistentSessionBindingIdentity
    /// The provider conversation the command was admitted for. It runs only against exactly this
    /// conversation; a fresh-start fallback or any other conversation refuses it.
    package let expectedProviderConversation: String
    package let selfCompactDispatchID: AgentSelfCompactionDispatchID?
    package let claudeWakeCompaction: ClaudeWakeCompactionAdmission?
    package let isClaudeOverflowRecovery: Bool

    package init(
        kind: Kind,
        expectedBinding: AgentPersistentSessionBindingIdentity,
        expectedProviderConversation: String,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        claudeWakeCompaction: ClaudeWakeCompactionAdmission? = nil,
        isClaudeOverflowRecovery: Bool = false
    ) {
        self.kind = kind
        self.expectedBinding = expectedBinding
        self.expectedProviderConversation = expectedProviderConversation
        self.selfCompactDispatchID = selfCompactDispatchID
        self.claudeWakeCompaction = claudeWakeCompaction
        self.isClaudeOverflowRecovery = isClaudeOverflowRecovery
    }

    package static func compact(
        expectedBinding: AgentPersistentSessionBindingIdentity,
        expectedProviderConversation: String,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        claudeWakeCompaction: ClaudeWakeCompactionAdmission? = nil,
        isClaudeOverflowRecovery: Bool = false
    ) -> AgentProviderControlCommand {
        AgentProviderControlCommand(
            kind: .compact,
            expectedBinding: expectedBinding,
            expectedProviderConversation: expectedProviderConversation,
            selfCompactDispatchID: selfCompactDispatchID,
            claudeWakeCompaction: claudeWakeCompaction,
            isClaudeOverflowRecovery: isClaudeOverflowRecovery
        )
    }

    /// The exact provider-bound text: the native slash command and nothing else.
    package var providerText: String {
        "/\(kind.rawValue)"
    }

    /// ACP runtimes whose advertised slash commands are the agent's own commands.
    ///
    /// OpenCode advertises the user's own commands and skills, so an advertised `compact` there may
    /// be a user command rather than native compaction; Cursor has no verified native command. Both
    /// stay unsupported whatever they advertise.
    package static func acpRuntimeAdvertisesNativeCommands(_ agent: AgentProviderKind) -> Bool {
        switch agent {
        case .devin, .grokBuild, .antigravity:
            true
        case .openCode, .cursor, .codexExec, .claudeCode, .claudeCodeGLM, .kimiCode, .customClaudeCompatible:
            false
        }
    }

    /// Whether `session`'s live ACP controller currently advertises `kind` in the provider session
    /// `providerConversation`. Live-unverified: no provider-recorded advertisement has been observed.
    @AgentSessionActor
    package static func acpSession(
        _ session: AgentTabSession,
        advertises kind: Kind,
        inProviderConversation providerConversation: String
    ) -> Bool {
        guard acpRuntimeAdvertisesNativeCommands(session.selectedAgent),
              let controller = session.acpController
        else { return false }
        return controller.advertisesCommand(kind.rawValue, inProviderSession: providerConversation)
    }
}

// MARK: - Direct-start options

/// Narrow opt-outs for a run started by something other than the local composer.
///
/// Every field defaults to the ordinary local-send behaviour, so adding one cannot change an
/// existing caller. Only a caller that must not act as "the target's next local send" sets any of
/// them.
package struct AgentDirectRunStartOptions: Equatable {
    /// Provider text approved by the composer is data, not a new slash invocation.
    package var skipsSlashExpansion: Bool
    /// Leaves `pendingHandoff` completely untouched: not prepended, not marked staged, not cleared,
    /// and not consulted for the history/payload decision.
    ///
    /// A staged handoff belongs to whoever types the target's next message. A cross-session delivery
    /// must not spend it: doing so would splice the target's own forked transcript into a turn a
    /// different session initiated, and would leave the local user's next message without the
    /// continuity it was staged for.
    package var ignoresPendingHandoff: Bool

    /// Marks this run as RepoPrompt's own lane-update follow-up rather than any kind of user send.
    ///
    /// A typed identity, deliberately **not** an empty-string check: "the caller passed no text" is a
    /// property a future refactor can produce by accident, whereas a wake ID can only come from the
    /// auto-wake coordinator. It carries no user-authored base instruction, appends no `.user` row,
    /// does not move `lastUserMessageAt`, and never consumes a staged handoff — the rendered lane
    /// claim the ordinary supplement path attaches is its whole new provider input.
    package var laneUpdateWakeID: UUID?
    package var periodicWakeID: UUID?

    /// Marks this run as a RepoPrompt-constructed provider maintenance command (an overseer
    /// compaction). Its provider input is exactly `command.providerText`: no user augmentation, no
    /// initial-thread context, no staged handoff, no oversight supplement, and no instruction or
    /// effort packaging, because any of those would turn a native command into inert prose.
    package var providerControlCommand: AgentProviderControlCommand?

    /// One dedicated continuation-note turn; never an ordinary user send or a fallback queue item.
    package var selfCompactDispatchID: AgentSelfCompactionDispatchID?

    /// Captured at producer scheduling time so a prior Stop cannot bless deferred work.
    package var stopFence: AgentRunStartStopFence?
    package var externalInputFence: AgentDispatchFence?
    /// Positive, exact retained-row candidate; absent for every non-composer producer.
    package var localComposerCandidate: UUID?
    /// Exact row appended by this submission, never inferred from transcript history.
    /// Auto-wake and maintenance producers append no user row and leave this absent.
    package var initialUserItemID: UUID?
    /// Original composer snapshot, separate from provider text containing prepared file bytes.
    package var restorationDraftText: String?
    /// Captured tags in a queued user turn have not passed the manual send check.
    package var requiresCompleteTaggedFiles: Bool

    package init(
        skipsSlashExpansion: Bool = false,
        ignoresPendingHandoff: Bool = false,
        laneUpdateWakeID: UUID? = nil,
        periodicWakeID: UUID? = nil,
        providerControlCommand: AgentProviderControlCommand? = nil,
        selfCompactDispatchID: AgentSelfCompactionDispatchID? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        externalInputFence: AgentDispatchFence? = nil,
        localComposerCandidate: UUID? = nil,
        initialUserItemID: UUID? = nil,
        restorationDraftText: String? = nil,
        requiresCompleteTaggedFiles: Bool = false
    ) {
        self.skipsSlashExpansion = skipsSlashExpansion
        self.ignoresPendingHandoff = ignoresPendingHandoff
        self.laneUpdateWakeID = laneUpdateWakeID
        self.periodicWakeID = periodicWakeID
        self.providerControlCommand = providerControlCommand
        self.selfCompactDispatchID = selfCompactDispatchID
        self.stopFence = stopFence
        self.externalInputFence = externalInputFence
        self.localComposerCandidate = localComposerCandidate
        self.initialUserItemID = initialUserItemID
        self.restorationDraftText = restorationDraftText
        self.requiresCompleteTaggedFiles = requiresCompleteTaggedFiles
    }

    package var skipsUserAugmentation: Bool {
        isLaneUpdate || periodicWakeID != nil || providerControlCommand != nil || selfCompactDispatchID != nil
            || externalInputFence?.isOperatorAnnouncement == true
    }

    package var isLaneUpdate: Bool {
        laneUpdateWakeID != nil
    }

    package static func periodicWake(
        wakeID: UUID,
        stopFence: AgentRunStartStopFence? = nil
    ) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            periodicWakeID: wakeID,
            stopFence: stopFence
        )
    }

    package static let `default` = AgentDirectRunStartOptions()

    /// Options for `agent_session_link.send`.
    package static let crossSessionDelivery = AgentDirectRunStartOptions(ignoresPendingHandoff: true)

    /// Options for one overseer-requested provider control command.
    package static func providerControl(_ command: AgentProviderControlCommand) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            providerControlCommand: command,
            selfCompactDispatchID: command.selfCompactDispatchID,
            stopFence: command.claudeWakeCompaction?.stopFence
        )
    }

    package static func selfCompactNote(requestID: UUID) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            selfCompactDispatchID: .init(requestID: requestID, stage: .note)
        )
    }

    /// Options for one automatic lane-update follow-up.
    package static func laneUpdate(
        wakeID: UUID,
        stopFence: AgentRunStartStopFence? = nil
    ) -> AgentDirectRunStartOptions {
        AgentDirectRunStartOptions(
            ignoresPendingHandoff: true,
            laneUpdateWakeID: wakeID,
            stopFence: stopFence
        )
    }
}

// MARK: - Start outcome

@AgentSessionActor
package final class AgentDispatchFence: Equatable {
    package let isCurrent: AgentDispatchCondition

    /// Re-reads ownership that `isCurrent` cannot see synchronously. Ask again after a queue wait,
    /// then re-check `isCurrent`. Nil when the synchronous check is already complete.
    package let revalidate: (() async -> Bool)?

    package nonisolated let isOperatorAnnouncement: Bool
    /// Creation already resolved the model. Discovery must not rewrite that selection during launch.
    package nonisolated let preservesModelSelection: Bool

    package init(
        isOperatorAnnouncement: Bool = false, preservesModelSelection: Bool = false, _ isCurrent: @escaping AgentDispatchCondition,
        revalidate: (() async -> Bool)? = nil
    ) {
        self.isOperatorAnnouncement = isOperatorAnnouncement
        self.preservesModelSelection = preservesModelSelection
        self.isCurrent = isCurrent
        self.revalidate = revalidate
    }

    package nonisolated static func == (lhs: AgentDispatchFence, rhs: AgentDispatchFence) -> Bool {
        lhs === rhs
    }
}

/// An idle external submission observes the existing provider admission boundary, not
/// the earlier transfer of a task to the session. Every provider-owned producer settles it.
@AgentSessionActor
package final class AgentRunDispatchObservation: Sendable {
    package enum Outcome: Equatable {
        case dispatched, queued, notAttempted, unconfirmed
    }

    /// The only text an announcement-classified launch may send. Without it that launch must refuse.
    package nonisolated let announcement: OperatorPresenceAnnouncement?
    private let sink = AgentSessionLinkManagedSteerSink()
    private var attempted = false
    private nonisolated let withdrawnLock = OSAllocatedUnfairLock(initialState: false)
    private var onDispatch: (@AgentSessionActor @Sendable () -> Void)?
    private var revokeWrite: (@AgentSessionActor () -> Void)?

    package nonisolated var isWithdrawn: Bool {
        withdrawnLock.withLock { $0 }
    }

    package nonisolated init(
        announcement: OperatorPresenceAnnouncement? = nil,
        onDispatch: (@AgentSessionActor @Sendable () -> Void)? = nil
    ) {
        self.announcement = announcement
        self.onDispatch = onDispatch
    }

    package func setOnDispatch(_ handler: @escaping @AgentSessionActor @Sendable () -> Void) {
        onDispatch = handler
    }

    package func beginAttempt() {
        attempted = true
    }

    /// Marks withdrawn synchronously from any actor, then invokes any installed transport revocation
    /// on `@AgentSessionActor`. Already-claimed writes still settle normally.
    package nonisolated func withdrawSynchronously() {
        withdrawnLock.withLock { $0 = true }
        Task { @AgentSessionActor [self] in
            withdraw()
        }
    }

    /// Stops the write if the transport has not claimed it. An already claimed write settles normally.
    package func withdraw() {
        withdrawnLock.withLock { $0 = true }
        revokeWrite?()
        revokeWrite = nil
    }

    package func installRevocation(_ revoke: @escaping @AgentSessionActor () -> Void) {
        guard !isWithdrawn else { return revoke() }
        revokeWrite = revoke
    }

    package func confirmDispatch() {
        let confirmed = onDispatch
        onDispatch = nil
        confirmed?()
        sink.resolve(.delivered(.runStarted))
    }

    /// A pending or ambiguous observation cannot authorize withdrawal.
    package var confirmedNotAttempted: Bool {
        if case .notAccepted? = sink.outcome { return true }
        return false
    }

    /// Use only when the transport guarantees that this input did not reach its write boundary.
    package func confirmNotAttempted() {
        revokeWrite = nil
        sink.resolve(.notAccepted(message: "Initial provider dispatch was not attempted."))
    }

    package func finish() {
        revokeWrite = nil
        if attempted {
            sink.resolve(.unconfirmed(message: "Initial provider dispatch was not confirmed."))
        } else {
            confirmNotAttempted()
        }
    }

    package func outcome() async -> Outcome {
        switch await sink.awaitOutcome(timeoutSeconds: nil) {
        case .delivered: .dispatched
        case .unconfirmed: .unconfirmed
        case .notAccepted: .notAttempted
        }
    }
}

/// Who gives a run's first message back when nothing was written to the provider.
package enum AgentRefusedInputOwner {
    case run
    /// The caller, if the run is refused before it starts. The run itself after that.
    case callerUntilStarted
    case caller
}

/// A run's first message, until something is written to the provider.
@AgentSessionActor
package struct AgentRunOpeningInput {
    package let rowID: UUID
    package let peer: AgentPeerInputOrigin?
    package let typedText: String?

    /// Create it while the send that typed the message still holds its claim.
    package init?(rowID: UUID?, session: AgentTabSession, startOutcome: AgentRunStartOutcomeRecorder?) {
        guard let rowID, startOutcome?.refusedInputOwner != .caller,
              session.items.last(where: { $0.id == rowID })?.hasNonLocalProvenance == false else { return nil }
        self.rowID = rowID
        peer = session.peerOrigin(ofRow: rowID)
        typedText = session.typedText(ofRow: rowID)
    }
}

/// Provider-neutral record of whether a run reached its provider pipeline.
///
/// Defaults to `.startFailed` on purpose: a path that returns without recording is a path nobody
/// proved started, and a receipt that says `run_start_failed` makes the observer poll, whereas a
/// wrong `run_started` makes it wait for output that will never arrive.
@AgentSessionActor
package final class AgentRunStartOutcomeRecorder {
    package enum Outcome: Equatable {
        /// The run reached its provider pipeline. Later provider failures are ordinary run failures.
        case accepted
        /// The run was rejected before provider startup. No provider turn exists.
        case startFailed(message: String?)

        package var didStart: Bool {
            self == .accepted
        }
    }

    /// Only the Claude proactive maintenance pipeline sets these. Start acceptance alone is not
    /// evidence of a successful compact, and another run's task must never resume the parked wake.
    package var claudeWakeCompactionTask: Task<Void, Never>?
    package var claudeWakeCompactionVerified = false

    package var acpInitialProvenance: [AgentACPSteeringAttemptLedger.ReplayableUserIntent]?

    /// Hand the queued row to the native task without retaining this recorder for the run.
    package var queuedClaudeDelivery: ((Bool) -> Void)?
    package private(set) var queuedClaudeDeliveryInstalled = false

    package func installQueuedClaudeDelivery() -> ((Bool) -> Void)? {
        guard queuedClaudeDelivery != nil else { return nil }
        var settle = queuedClaudeDelivery
        queuedClaudeDelivery = nil
        queuedClaudeDeliveryInstalled = true
        return { sent in
            let complete = settle
            settle = nil
            complete?(sent)
        }
    }

    package var onQueuedFileReservation: ((UUID) -> Void)?
    package var acpInitialDelivery: AgentACPSteeringAttemptLedger.InitialDelivery?
    package var dispatchObservation: AgentRunDispatchObservation?

    package var refusedInputOwner = AgentRefusedInputOwner.run
    /// The refused start already gave the message back, so the caller must not do it again.
    package var returnedInput = false

    package private(set) var hasRecordedOutcome = false
    package private(set) var outcome: Outcome = .startFailed(message: nil) {
        didSet { hasRecordedOutcome = true }
    }

    /// The composer takes this message back if it is refused before sending, and shows the reason.
    /// The runner then reports the reason here instead of adding an error row to the chat. It also leaves
    /// marking the row as composer input to the composer, which can only remove an unchanged row.
    package var returnsUnsentMessage = false
    package var recoverUnwrittenProviderSwitch: (@AgentSessionActor (AgentSessionLinkPromptDispatchID) async -> Void)?
    package var recoverRejectedCodexStart: (@AgentSessionActor (AgentRunOwnership, String, _ beforeTurn: Bool) async -> Void)?

    package let allowsStartup: () -> Bool
    /// Checked inside async runner tasks after the run enters `.running` and releases its pre-start
    /// scheduling/composer claim. Defaults to `{ true }` so pre-start-only startup guards are never
    /// re-evaluated after handoff.
    package let allowsPostStartDispatch: () -> Bool
    private let attemptStarted: ((AgentRunOwnership) -> Void)?

    package init(
        allowsStartup: @escaping () -> Bool = { true },
        allowsPostStartDispatch: @escaping () -> Bool = { true },
        attemptStarted: ((AgentRunOwnership) -> Void)? = nil
    ) {
        self.allowsStartup = allowsStartup
        self.allowsPostStartDispatch = allowsPostStartDispatch
        self.attemptStarted = attemptStarted
    }

    package func recordNewAttempt(_ ownership: AgentRunOwnership) {
        attemptStarted?(ownership)
    }

    package func recordAccepted() {
        outcome = .accepted
    }

    package func recordStartFailure(message: String?) {
        outcome = .startFailed(message: message)
    }
}
