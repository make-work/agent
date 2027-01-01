import Foundation
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

// The wake coordinator: temporary admission policy for one observer's automatic lane-update turns.
//
// Owns the single reserved `AgentSessionLinkAutoWakeAttempt` slot on each `AgentTabSession.oversight`,
// the admission decision (`AgentSessionLinkWakeAdmissionDecision`), failure suppression, the
// per-lane snooze mutation/expiry bookkeeping, and the physical-dispatch acquisition fence. It owns
// no authority, no queue, and no prompt text: `DomainAgentSessionLinkAuthority` decides grants,
// `AgentSessionLinkPassiveStatusNotices` is the canonical queue it reads, and
// `AgentSessionLinkPromptContext` renders the immutable claim it reserves before any provider call.
// Invariants worth reading twice: snooze suppresses routine *admission*, never delivery; exact
// purposeful attention bypasses selection and snooze but no other gate; and a
// `.cancelledBeforeDispatch` tombstone is a transport fence, not dead state — only a path that can
// prove no transport call happened may release it, and `cancelAgentSessionLinkAutoWake` is not
// idempotent across phases.

// MARK: - Attempt state

/// The single automatic lane-update follow-up one exact observer incarnation may reserve.
///
/// Deliberately tiny. It stores an identity, a position in the queue, a phase, and a cancellable
/// task — never entries, previews, or overflow details. The bridge-owned reducer stays the only
/// authority on what the turn will actually say, so a scheduled wake can never ship a stale payload
/// it captured at scheduling time.
package enum AgentSessionLinkPhysicalDispatchOutcome: Equatable {
    /// The dispatch was retracted before its provider transport boundary.
    case notAttempted
    /// The provider's existing acceptance signal settled the claim.
    case accepted
    /// The physical call began, but no definitive acceptance or rejection was observed.
    case ambiguous
}

package struct AgentSessionLinkHostMarkerPlacement: Equatable {
    package let sequenceIndex: Int
    package let generation: UInt64

    package init(sequenceIndex: Int, generation: UInt64) {
        self.sequenceIndex = sequenceIndex
        self.generation = generation
    }
}

package struct AgentSessionLinkAutoWakeAttempt {
    package enum Phase: Equatable {
        /// Gates passed; waiting for the observer to become dispatchable.
        case scheduled
        /// Parked behind an active run, a terminal commit, or an accepted successor.
        case awaitingSettlement
        /// The coordinator is preparing provider input, but no physical call is owned yet.
        case preparingDispatch
        /// Preparation lost ownership; retained only to make every late provider seam fail closed.
        case cancelledBeforeDispatch
        /// The provider call may be in flight. A local user send no longer cancels it.
        case dispatching
    }

    package let wakeID: UUID
    package let observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    package struct QueueEvidence {
        package let epoch: UUID
        package var revision: UInt64
        package var fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint

        package init(
            epoch: UUID,
            revision: UInt64,
            fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint
        ) {
            self.epoch = epoch
            self.revision = revision
            self.fingerprint = fingerprint
        }
    }

    /// Periodic admission has no queue evidence. Notification admission always supplies it.
    package var queue: QueueEvidence?
    /// Periodic producer fence captured at reservation. Notification wakes capture at preparation.
    package var stopFence: AgentRunStartStopFence?
    package var queueEpoch: UUID? {
        queue?.epoch
    }

    package var wakeFingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint? {
        queue?.fingerprint
    }

    /// Captured producer identity, independent of whether a supplement was owed.
    /// Nonsemantic shared lifetime, never claim/cache identity. Provider locals retain it across awaits.
    package var quietMarkerProducerLifetime: AgentQuietMarkerProducerLifetime?
    package var acpMarkerPlacement: (owner: AgentRunOwnership, placement: AgentSessionLinkHostMarkerPlacement)?
    package var periodicProducerDispatchID: AgentSessionLinkPromptDispatchID?
    package var periodicStartReturned = false
    package var periodicComposerAttemptID: UUID?
    package var periodicProducerTask: Task<Void, Never>?
    /// Why this attempt was admitted: ordinary routine content, one exact purposeful-attention
    /// occurrence, or the user's own one-shot `Wake now`.
    ///
    /// Selected immediately before the claim is reserved. Once preparation begins it is left alone;
    /// the immutable claim, not later queue absorption, decides what the physical call attempted.
    ///
    /// Stored rather than re-derived because every later gate evaluates the *same* basis the
    /// reservation was made under, and a manual basis has no queue state that could recover it.
    package var admissionBasis: AgentSessionLinkWakeAdmissionDecision.Basis
    /// Only retries of this physical wake may disregard its own interval stamp.
    package var acquiredInterval: (stamp: AgentSessionLinkOversightWakeDispatch, priorDeadline: ContinuousClock.Instant?)?
    /// Acquisition freezes status and attention. Overlapping handoffs add only released messages
    /// and never retract evidence from an earlier provider call.
    package var attemptedFingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    package var physicalOutcome: AgentSessionLinkPhysicalDispatchOutcome
    package var phase: Phase
    package var task: Task<Void, Never>?
    /// Effective per-pair turn limit captured when this attempt's admission basis was frozen.
    /// Zero means unlimited (off) at admission time.
    package var admittedTurnLimit: Int = 0
    /// Paying pair and immutable cause selected for this automatic wake when limit > 0.
    package var payingTurnBudgetPair: DomainAgentSessionLinkPairKey?
    package var payingTurnBudgetPeerSessionID: UUID?
    package var payingTurnBudgetCause: AgentSessionLinkTurnBudgetCause?
    /// Committed debit shared across reentry, provider switch, queued fallback, and accepted replay.
    package var committedTurnBudgetDebit: AgentSessionLinkTurnBudgetDebit?

    /// The exact occurrence whose routine-policy exception this attempt requires, or `nil` for a
    /// routine or manual basis. Projection of `admissionBasis`, never a second stored truth.
    package var requiredAttentionOccurrence:
        AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity?
    {
        admissionBasis.requiredAttentionOccurrence
    }

    package var requiredOverseerMessageOccurrence:
        AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity?
    {
        admissionBasis.requiredOverseerMessageOccurrence
    }

    /// Whether the user's own `Wake now` reserved this attempt.
    package var isManual: Bool {
        admissionBasis == .manual
    }

    /// Keep-alive and a finished Oracle start the same kind of turn, so they share one producer.
    package var isPeriodic: Bool {
        admissionBasis == .periodic || isOracleFinished
    }

    package var isOracleFinished: Bool {
        admissionBasis == .oracleFinished
    }

    package init(
        wakeID: UUID,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        queueEpoch: UUID?,
        queueRevision: UInt64,
        wakeFingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        admissionBasis: AgentSessionLinkWakeAdmissionDecision.Basis,
        attemptedFingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        physicalOutcome: AgentSessionLinkPhysicalDispatchOutcome,
        phase: Phase,
        task: Task<Void, Never>?,
        stopFence: AgentRunStartStopFence? = nil
    ) {
        self.wakeID = wakeID
        self.observerEndpoint = observerEndpoint
        self.stopFence = stopFence
        if let queueEpoch, let wakeFingerprint {
            queue = QueueEvidence(epoch: queueEpoch, revision: queueRevision, fingerprint: wakeFingerprint)
        }
        self.admissionBasis = admissionBasis
        self.attemptedFingerprint = attemptedFingerprint
        self.physicalOutcome = physicalOutcome
        self.phase = phase
        self.task = task
    }

    package var queueRevision: UInt64 {
        queue?.revision ?? 0
    }
}

/// Why an unaccepted attempt was released.
package enum AgentSessionLinkAutoWakeCancellationReason: String {
    case settingDisabled = "setting_disabled"
    case endpointInvalidated = "endpoint_invalidated"
    case queueCleared = "queue_cleared"
    case naturalDeliveryWon = "natural_delivery_won"
    case localUserWon = "local_user_won"
    /// User or managed Stop: never proves a physical provider call was absent.
    case userStop = "user_stop"
    case eligibilityLost = "eligibility_lost"
    case shutdown
    /// The required lane claim disappeared before any provider call could begin.
    case requiredClaimUnavailable = "required_claim_unavailable"
    /// The paying pair's automatic turn budget was exhausted before provider call acquisition.
    case turnBudgetExhausted = "turn_budget_exhausted"
    /// Automatic turn budget storage/schema was unavailable under an enabled limit.
    case turnBudgetUnavailable = "turn_budget_unavailable"

    /// Whether this reason definitively proves that no physical provider call occurred.
    ///
    /// Queue changes do not prove that once dispatch ownership has been acquired: a natural receipt,
    /// unlink, or transient publication can race a suspended provider call. Only the dispatch path's
    /// own pre-call refusal or definitive return may release that identity.
    package var definitivelyNoPhysicalCall: Bool {
        switch self {
        case .requiredClaimUnavailable, .turnBudgetExhausted, .turnBudgetUnavailable: true
        default: false
        }
    }
}

// MARK: - Admission decision

/// The one answer the wake coordinator gives a fresh queue publication: may this lane state start an
/// automatic turn right now, and if not, which gate said no.
///
/// Read top-down, the pipeline is three questions in a fixed order:
///
/// 1. **Basis** — is there a selected, unsnoozed routine status entry, admissible unattributed
///    overflow, or one exact pending purposeful-attention occurrence? Attention is the named
///    bypass of master Auto-wake, that lane's own toggle, and that lane's snooze; it changes none of
///    them and broadens nothing else.
/// 2. **Suppression** — is that basis exactly the structural shape a prior attempt already failed?
/// 3. **Prompt eligibility** — can the observer's provider context carry a supplement at all?
///
/// Hitchhikers are deliberately outside this decision. A snoozed or unselected lane's coalesced rows
/// ride along in whatever claim an admitted wake, or a turn the observer's own user started, renders
/// (`AgentSessionLinkAutoWakeAdmission.routineLaneAdmits` is the predicate that tells the two
/// apart at the physical fence); this type answers only whether a turn may start.
package enum AgentSessionLinkWakeAdmissionDecision: Equatable {
    package enum Basis: Equatable {
        /// A selected, unsnoozed lane has a pending status entry, or unattributed overflow may wake
        /// on its own.
        case routineStatusOrOverflow
        /// One exact pending purposeful-attention occurrence admits in spite of master Auto-wake,
        /// that lane's own toggle, that lane's snooze, and the routine wake interval — without
        /// changing any of them. The occurrence is frozen onto the attempt so preparation and
        /// physical acquisition can fail closed if it stops being pending under the exact current
        /// grant.
        case purposefulAttention(AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity)
        /// Exact message occurrence admitted under the purposeful wake policy.
        case purposefulOverseerMessage(AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity)
        /// The observer's own user asked for pending updates to be processed now.
        ///
        /// Ignores routine selection, snooze, the interval, and failure suppression for this attempt
        /// only, changing none of them; every hard gate still applies, and the permission dies with
        /// the attempt.
        case manual
        /// A due idle timer, never inferred from queue content.
        case periodic
        /// A background Oracle of this chat finished and its agent has not been told.
        case oracleFinished
    }

    /// Raw values are the DEBUG gate-log vocabulary, single-sourced here.
    package enum SuppressionReason: String, Equatable {
        /// No selected, unsnoozed routine content and no exact attention occurrence.
        case noAdmissionBasis = "blocked.noAdmissionBasis"
        /// The only basis is the exact structural shape already parked in failure suppression.
        case failureSuppressed = "suppressed"
        /// Routine content would admit, but this observer's minimum routine wake interval has not
        /// elapsed. Reported only when nothing else would have refused the wake anyway.
        case routineIntervalDeferred = "blocked.routineInterval"
        /// The observer's provider context cannot carry a supplement right now.
        case promptIneligible = "blocked.ineligible"
        /// Every otherwise admissible pair is on hold under the enabled automatic turn limit.
        case turnBudgetHeld = "blocked.turnBudgetHeld"
        /// Automatic turn budget storage/schema is unavailable while the limit is enabled.
        case turnBudgetUnavailable = "blocked.turnBudgetUnavailable"
    }

    case admit(Basis)
    case suppress(SuppressionReason)
}

package extension AgentSessionLinkWakeAdmissionDecision.Basis {
    /// What the reserved attempt must carry: the exact occurrence for an attention-admitted wake,
    /// nothing for a routine or manual one.
    var requiredAttentionOccurrence: AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity? {
        switch self {
        case .routineStatusOrOverflow, .purposefulOverseerMessage, .manual, .periodic, .oracleFinished: nil
        case let .purposefulAttention(occurrence): occurrence
        }
    }

    var requiredOverseerMessageOccurrence: AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? {
        switch self {
        case .routineStatusOrOverflow, .purposefulAttention, .manual, .periodic, .oracleFinished: nil
        case let .purposefulOverseerMessage(occurrence): occurrence
        }
    }
}

/// Named target-side commands for wake scheduling, cancellation, and policy reconciliation.
package enum AgentSessionLinkWakeCommand {
    case noteOpportunity(AgentSessionLinkPassiveStatusNotices.Snapshot, endpoint: DomainAgentSessionLinkEndpointIdentity)
    case cancel(endpoint: DomainAgentSessionLinkEndpointIdentity, reason: AgentSessionLinkAutoWakeCancellationReason)
    case clearSuppression(endpoint: DomainAgentSessionLinkEndpointIdentity)
    case noteRoutineIntervalChanged(endpoint: DomainAgentSessionLinkEndpointIdentity)
    case reconcilePeriodic(endpoint: DomainAgentSessionLinkEndpointIdentity)
}

/// Named target-side command for a user-initiated `Wake now` request.
package struct AgentSessionLinkManualWakeCommand {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity

    package init(endpoint: DomainAgentSessionLinkEndpointIdentity) {
        self.endpoint = endpoint
    }
}

/// Named target-side command for an observer-local per-lane Auto-wake snooze mutation.
package struct AgentSessionLinkWakeSnoozeCommand {
    package let endpoint: DomainAgentSessionLinkEndpointIdentity
    package let targetSessionID: UUID
    package let expectedReference: DomainAgentSessionLinkReference
    package let command: AgentSessionLinkAutoWakeSnoozeCommand
    package let origin: AgentSessionLinkAutoWakeSnoozeOrigin

    package init(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        targetSessionID: UUID,
        expectedReference: DomainAgentSessionLinkReference,
        command: AgentSessionLinkAutoWakeSnoozeCommand,
        origin: AgentSessionLinkAutoWakeSnoozeOrigin
    ) {
        self.endpoint = endpoint
        self.targetSessionID = targetSessionID
        self.expectedReference = expectedReference
        self.command = command
        self.origin = origin
    }
}

/// Durable periodic-idle wake policy delta for one observer endpoint.
package enum AgentSessionLinkPeriodicIdleWakeChange {
    case enabled(Bool)
    case intervalSeconds(Int)
}

/// Durable wake policy delta for one observer endpoint.
package enum AgentSessionLinkWakePolicyChange {
    case automaticUpdates(Bool)
    case selectedTargets(Set<UUID>)
    case routineInterval(enabled: Bool, seconds: Int)
    case periodicIdle(AgentSessionLinkPeriodicIdleWakeChange)
}

/// Named target-side command for updating durable wake policy on one exact endpoint.
package struct AgentSessionLinkWakePolicyCommand {
    package let change: AgentSessionLinkWakePolicyChange
    package let endpoint: DomainAgentSessionLinkEndpointIdentity

    package init(change: AgentSessionLinkWakePolicyChange, endpoint: DomainAgentSessionLinkEndpointIdentity) {
        self.change = change
        self.endpoint = endpoint
    }
}

/// One value rather than five recomputations: reservation, absorption, selection fencing, snooze
/// mutation, deadline expiry, readiness settlement, and the physical-acquisition fence all read
/// this, so an attempt can never be admitted under a rule the fence does not share.
package struct AgentSessionLinkAutoWakeAdmission {
    /// The lanes that would admit routine status under selection and snooze alone — or, for a
    /// manual attempt, every exact live lane. Every other live lane is a hitchhiker: its rows
    /// still render in an admitted claim, but they are never the reason a turn starts.
    ///
    /// Deliberately *pre-interval*, because the timer and the countdown need the counterfactual.
    package let routineLanesBeforeInterval:
        [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
    /// At least one pending entry belongs to a pre-interval routine-admitting lane.
    package let hasConcreteEntryBeforeInterval: Bool
    package let overflowAloneMayWakeBeforeInterval: Bool
    /// Purposeful attention belongs to an exact live lane and deliberately ignores routine
    /// Auto-wake selection, that lane's snooze, and the routine interval. The request remains
    /// generation-qualified; it does not broaden status or overflow admission for that lane.
    package let admittingAttentionOccurrences:
        [AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity]
    package let admittingOverseerMessageOccurrences:
        [AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity]
    /// The strictly-future routine-interval deadline currently deferring routine admission, or
    /// `nil` when limiting is off, elapsed, stamped by another incarnation, or bypassed.
    package let routineDeferredUntil: ContinuousClock.Instant?
    /// Whether this calculation was made for the user's own `Wake now`.
    package let isManual: Bool
    package var admittingRoutineStatusCauses: [(reference: DomainAgentSessionLinkReference, targetSessionID: UUID)]
    package var turnBudgetBlockedReason: AgentSessionLinkWakeAdmissionDecision.SuppressionReason?

    package init(
        routineLanesBeforeInterval: [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane],
        hasConcreteEntryBeforeInterval: Bool,
        overflowAloneMayWakeBeforeInterval: Bool,
        admittingAttentionOccurrences: [AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity],
        admittingOverseerMessageOccurrences: [AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity],
        routineDeferredUntil: ContinuousClock.Instant?,
        isManual: Bool,
        admittingRoutineStatusCauses: [(reference: DomainAgentSessionLinkReference, targetSessionID: UUID)] = [],
        turnBudgetBlockedReason: AgentSessionLinkWakeAdmissionDecision.SuppressionReason? = nil
    ) {
        self.routineLanesBeforeInterval = routineLanesBeforeInterval
        self.hasConcreteEntryBeforeInterval = hasConcreteEntryBeforeInterval
        self.overflowAloneMayWakeBeforeInterval = overflowAloneMayWakeBeforeInterval
        self.admittingAttentionOccurrences = admittingAttentionOccurrences
        self.admittingOverseerMessageOccurrences = admittingOverseerMessageOccurrences
        self.routineDeferredUntil = routineDeferredUntil
        self.isManual = isManual
        self.admittingRoutineStatusCauses = admittingRoutineStatusCauses
        self.turnBudgetBlockedReason = turnBudgetBlockedReason
    }

    /// The lanes that may admit routine status *right now*.
    ///
    /// Emptied rather than merely reported while the interval defers: `routineLaneAdmits` is what
    /// the physical fence uses to tell a basis from a hitchhiker, so a boolean-only gate would
    /// still let a deferred rendered row justify a provider call.
    package var routineAdmittingLanes:
        [DomainAgentSessionLinkReference: AgentSessionLinkPassiveStatusNotices.AutoWakeLane]
    {
        routineDeferredUntil == nil ? routineLanesBeforeInterval : [:]
    }

    package var hasConcreteAdmittingEntry: Bool {
        routineDeferredUntil == nil && hasConcreteEntryBeforeInterval
    }

    package var overflowAloneMayWake: Bool {
        routineDeferredUntil == nil && overflowAloneMayWakeBeforeInterval
    }

    package var hasAdmissionBasis: Bool {
        hasConcreteAdmittingEntry
            || overflowAloneMayWake
            || !admittingAttentionOccurrences.isEmpty
            || !admittingOverseerMessageOccurrences.isEmpty
    }

    /// Whether a status row from this lane counts as a routine basis rather than a hitchhiker.
    package func routineLaneAdmits(_ reference: DomainAgentSessionLinkReference) -> Bool {
        routineAdmittingLanes[reference] != nil
    }

    /// The interval deadline that currently owes exactly one reevaluation, or `nil`.
    ///
    /// One truth behind both the armed deadline and the countdown: routine content would admit
    /// but for the interval, is not the shape already parked in suppression, and the provider
    /// context could carry it. Anything else would arm a timer for a wake that cannot happen.
    package func routineDeferralOwingReevaluation(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        promptEligible: () -> Bool
    ) -> ContinuousClock.Instant? {
        guard let routineDeferredUntil,
              hasConcreteEntryBeforeInterval || overflowAloneMayWakeBeforeInterval
        else {
            return nil
        }
        if let suppressed,
           !addsAdmissionContent(fingerprint, after: suppressed)
        {
            return nil
        }
        guard promptEligible() else { return nil }
        return routineDeferredUntil
    }

    /// The full fresh-reservation verdict, in the fixed order the pipeline asks its questions.
    ///
    /// `promptEligible` is a closure so the provider-context read happens only once the cheaper
    /// basis and suppression gates have passed, exactly as the inline guards it replaced did.
    package func decision(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?,
        promptEligible: () -> Bool
    ) -> AgentSessionLinkWakeAdmissionDecision {
        guard hasAdmissionBasis else {
            if let turnBudgetBlockedReason {
                return .suppress(turnBudgetBlockedReason)
            }
            // Truthful only when the interval is the *sole* remaining delay; a suppressed or
            // prompt-ineligible queue keeps reporting the gate that would have refused it anyway.
            if routineDeferralOwingReevaluation(
                fingerprint: fingerprint,
                suppressed: suppressed,
                promptEligible: promptEligible
            ) != nil {
                return .suppress(.routineIntervalDeferred)
            }
            return .suppress(.noAdmissionBasis)
        }
        guard hasUnsuppressedAdmissionBasis(fingerprint: fingerprint, suppressed: suppressed) else {
            return .suppress(.failureSuppressed)
        }
        guard promptEligible() else { return .suppress(.promptIneligible) }
        // The user asked for this one explicitly, so it is neither a routine nor an attention
        // basis and must not be re-derived from queue state that deliberately did not admit it.
        if isManual { return .admit(.manual) }
        if let occurrence = requiredOverseerMessageOccurrence(
            fingerprint: fingerprint,
            suppressed: suppressed
        ) {
            return .admit(.purposefulOverseerMessage(occurrence))
        }
        if let occurrence = requiredAttentionOccurrence(
            fingerprint: fingerprint,
            suppressed: suppressed
        ) {
            return .admit(.purposefulAttention(occurrence))
        }
        return .admit(.routineStatusOrOverflow)
    }

    private var hasOrdinaryAdmissionBasis: Bool {
        hasConcreteAdmittingEntry || overflowAloneMayWake
    }

    /// A receipt can shrink the queue without producing a new wake reason. Compare the
    /// current occurrences against the failure, so settling edges cannot re-arm survivors.
    private func addsRoutineContent(
        _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        after suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint
    ) -> Bool {
        if fingerprint.queueEpoch != suppressed.queueEpoch || fingerprint.overflowProduced > suppressed.overflowProduced {
            return true
        }
        guard !fingerprint.edges.isEmpty, fingerprint.edges != suppressed.edges else { return false }
        let previousEdges = Set(suppressed.edges)
        return fingerprint.edges.contains { !previousEdges.contains($0) }
    }

    private func addsAdmissionContent(
        _ fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        after suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint
    ) -> Bool {
        addsRoutineContent(fingerprint, after: suppressed)
            || !unsuppressedAdmittingAttentionOccurrences(suppressed: suppressed).isEmpty
            || !admittingOverseerMessageOccurrences.isEmpty
    }

    package func unsuppressedAdmittingAttentionOccurrences(
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    ) -> [AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity] {
        guard !isManual, let suppressed else { return admittingAttentionOccurrences }
        let suppressedOccurrences = Set(suppressed.attentionOccurrences)
        return admittingAttentionOccurrences.filter {
            !suppressedOccurrences.contains($0)
        }
    }

    package func ordinaryAdmissionBasisIsSuppressed(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    ) -> Bool {
        guard hasOrdinaryAdmissionBasis, let suppressed else { return false }
        return !addsRoutineContent(fingerprint, after: suppressed)
    }

    /// Whether the publication has a basis that is not the exact structural failure already
    /// parked in suppression.
    ///
    /// An attention occurrence without matching exact live lane membership is deliberately absent
    /// from `admittingAttentionOccurrences`, so stale authority cannot re-arm an otherwise
    /// suppressed status shape merely by changing the queue's full fingerprint.
    ///
    /// A manual attempt ignores suppression for itself alone, and neither clears nor rewrites the
    /// stored fingerprint, so a later automatic publication of the same shape stays suppressed.
    package func hasUnsuppressedAdmissionBasis(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    ) -> Bool {
        guard hasAdmissionBasis else { return false }
        if isManual { return true }
        guard let suppressed else { return true }
        return addsAdmissionContent(fingerprint, after: suppressed)
    }

    package func requiredOverseerMessageOccurrence(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    ) -> AgentSessionLinkPassiveStatusNotices.OverseerMessageOccurrenceIdentity? {
        guard !hasOrdinaryAdmissionBasis || ordinaryAdmissionBasisIsSuppressed(
            fingerprint: fingerprint,
            suppressed: suppressed
        ) else { return nil }
        return admittingOverseerMessageOccurrences.first
    }

    /// Attention is required when no ordinary basis admits, or when attention is the only thing
    /// that makes an otherwise failure-suppressed ordinary shape new.
    package func requiredAttentionOccurrence(
        fingerprint: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint,
        suppressed: AgentSessionLinkPassiveStatusNotices.WakeEligibilityFingerprint?
    ) ->
        AgentSessionLinkPassiveStatusNotices.AttentionOccurrenceIdentity?
    {
        guard let first = admittingAttentionOccurrences.first else { return nil }
        let newlyAdmitting = unsuppressedAdmittingAttentionOccurrences(
            suppressed: suppressed
        )
        if !hasOrdinaryAdmissionBasis {
            if let newlyAdmitting = newlyAdmitting.first {
                return newlyAdmitting
            }
            guard let suppressed else { return first }
            // A newly produced status or overflow may still re-arm this occurrence. A receipt
            // settling existing content cannot replace the attempt's required successor.
            guard addsRoutineContent(fingerprint, after: suppressed) else { return nil }
            return first
        }
        guard ordinaryAdmissionBasisIsSuppressed(
            fingerprint: fingerprint,
            suppressed: suppressed
        ) else { return nil }
        return newlyAdmitting.first
    }
}
