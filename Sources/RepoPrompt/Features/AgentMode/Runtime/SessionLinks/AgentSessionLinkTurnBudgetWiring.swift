import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptPersistence
import RepoPromptSettingsCore

/// Cohesive PR 4 bridge and execution-runtime helpers kept outside the
/// `AgentSessionLinkRuntimeBridge*` and `AgentSessionLinkExecutionRuntime*` type families.
@AgentSessionActor
enum AgentSessionLinkTurnBudgetWiring {
    // MARK: - Direct Send / Steer / Compact Commit Boundary

    static func directDispatchID(
        kind: DirectCauseKind,
        reservation: DomainAgentSessionLinkSendReservation,
        idempotencyKey: String
    ) -> String {
        let prefix = switch kind {
        case .send: "send"
        case .steer: "steer"
        case .compact: "compact"
        }
        return "\(prefix):\(reservation.linkID.uuidString):\(reservation.linkGeneration):\(idempotencyKey)"
    }

    static func commitSendAuthorization(
        bridge: AgentSessionLinkRuntimeBridge,
        lease: DomainAgentSessionLinkLease,
        reservation: DomainAgentSessionLinkSendReservation,
        idempotencyKey: String,
        causeKind: DirectCauseKind,
        requiresManagement: Bool,
        commitFence: AgentSessionLinkRuntimeBridge.SendCommitFence?,
        dispatchID: String
    ) async -> AgentSessionLinkSendCommitOutcome {
        let pair = DomainAgentSessionLinkPairKey(lease.observer.sessionID, lease.target.sessionID)
        // For queued `when_sendable` drains (`commitFence != nil`), check turn-budget capacity
        // BEFORE crossing the cancellation cutoff (`willCommit()`). That holds the same parked
        // entry visibly (still replaceable and cancellable) instead of terminating it.
        if commitFence != nil, let pair, bridge.turnBudget.effectiveLimit() > 0 {
            switch await bridge.turnBudget.checkCapacityBeforeCutoff(pair: pair) {
            case .available:
                break
            case .exhausted:
                return .turnBudgetExhausted
            case .unavailable:
                return .turnBudgetUnavailable
            }
        }
        if let commitFence, !commitFence.willCommit() {
            return .linkRevoked
        }
        let authOutcome = await AgentSessionLinkSendCommitOutcome(
            bridge.authority.commitSendAuthorization(
                reservation: reservation,
                linkGeneration: reservation.linkGeneration,
                requiresManagement: requiresManagement
            )
        )
        guard authOutcome == .committed else {
            return authOutcome
        }
        // The charge and the target's own preparation still suspend. Hold the link's proof so
        // `directLocalReleaseFailure` can refuse a delivery whose link is removed meanwhile.
        guard let linkProof = await bridge.authority.commitAuthorization(for: lease) else {
            return .linkRevoked
        }
        linkProofs[dispatchID] = linkProof
        if let pair, bridge.turnBudget.effectiveLimit() > 0 {
            let cause: AgentSessionLinkTurnBudgetCause = switch causeKind {
            case .send: .directSend(idempotencyKey: idempotencyKey)
            case .steer: .directSteer(idempotencyKey: idempotencyKey)
            case .compact: .directCompact(idempotencyKey: idempotencyKey)
            }
            switch await bridge.turnBudget.spendTurn(
                pair: pair,
                logicalDispatchID: dispatchID,
                cause: cause
            ) {
            case .unlimited:
                break
            case .debited:
                registerPaidDirectTransaction(dispatchID)
            case .exhausted:
                return .turnBudgetExhausted
            case .deletedSession:
                return .linkRevoked
            case .unavailable:
                return .turnBudgetUnavailable
            }
        }
        // The charge suspended, so a link removed during it is refused here for every caller.
        guard linkIsHeld(dispatchID: dispatchID) else { return .linkRevoked }
        commitFence?.didCommit()
        return .committed
    }

    enum DirectCauseKind {
        case send
        case steer
        case compact
    }

    private static var paidDirectTransactionIDs: Set<String> = []
    /// Held from the commit until the transaction returns, so a removal in between is seen.
    private static var linkProofs: [String: DomainAgentSessionLinkCommitAuthorization] = [:]

    static func registerPaidDirectTransaction(_ dispatchID: String) {
        paidDirectTransactionIDs.insert(dispatchID)
    }

    /// Forgets a finished transaction, paid or not. Call before its reservation is settled: after
    /// that a retry may reuse the same dispatch ID.
    static func unregisterPaidDirectTransaction(_ dispatchID: String) {
        linkProofs[dispatchID] = nil
        paidDirectTransactionIDs.remove(dispatchID)
    }

    /// `false` once the link behind an unfinished direct transaction has been removed. Ask again after
    /// every suspension, paid or not.
    static func linkIsHeld(dispatchID: String?) -> Bool {
        guard let linkProof = dispatchID.flatMap({ linkProofs[$0] }) else { return true }
        return (try? linkProof.withAuthorization { true }) == true
    }

    /// Synchronous local-release guard bound to one exact reservation / logical dispatch ID.
    /// Prevents an input admitted while the limit was off from slipping through after a limit is
    /// enabled mid-flight, even if another transaction on the same link paid. A debit already
    /// committed under an earlier positive policy remains valid for its own logical dispatch ID.
    static func permitsDirectLocalRelease(dispatchID: String?) -> Bool {
        guard AgentSessionLinkRuntimeBridge.shared.turnBudget.effectiveLimit() > 0 else {
            return true
        }
        guard let dispatchID else { return false }
        return paidDirectTransactionIDs.contains(dispatchID)
    }

    /// The last check before a direct transaction writes its row. Refuses one whose link was removed
    /// after the commit. Otherwise returns the accurate refusal reason when an unpaid transaction is
    /// blocked at local release: distinguishes storage unavailability, known pair exhaustion, and a
    /// newly-enabled policy (retryable `.targetBusy` so an unheld pair is never misreported as
    /// exhausted).
    static func directLocalReleaseFailure(
        dispatchID: String?,
        pair: DomainAgentSessionLinkPairKey? = nil
    ) -> AgentSessionLinkSendFailure? {
        guard linkIsHeld(dispatchID: dispatchID) else { return .linkRevoked }
        guard !permitsDirectLocalRelease(dispatchID: dispatchID) else { return nil }
        let budget = AgentSessionLinkRuntimeBridge.shared.turnBudget
        if budget.isStorageUnavailable {
            return .turnBudgetUnavailable
        }
        if let pair, budget.isKnownHeld(pair: pair) {
            return .turnBudgetExhausted
        }
        return .targetBusy
    }

    /// Captures an immutable payment/policy guard for direct transactions whose async startup or
    /// provider delivery may outlive the outer bridge `await`:
    /// - If `dispatchID` already paid, it stays permitted (even after `unregister`).
    /// - If it was unpaid (admitted while `automaticLinkTurnLimit == 0`), it remains permitted
    ///   ONLY while the effective limit stays `0`.
    /// - Either way, removing the link ends it. A closed window or a workspace switch does not: a
    ///   steer already reported as queued still goes out.
    static func immutableDirectReleaseGuard(dispatchID: String?) -> @Sendable () -> Bool {
        let wasPaid = dispatchID.map { paidDirectTransactionIDs.contains($0) } ?? false
        let linkProof = dispatchID.flatMap { linkProofs[$0] }
        let turnBudget = AgentSessionLinkRuntimeBridge.shared.turnBudget
        return {
            guard linkProof?.linkWasRemoved != true else { return false }
            return wasPaid || turnBudget.cachedEffectiveLimit == 0
        }
    }

    /// Composes an existing `AgentDispatchFence` with the immutable turn-budget release guard and
    /// originating route check so queued Codex fallback entries re-validate both before enqueue
    /// and before every drain or retry attempt.
    static func composedFallbackExternalInputFence(
        base: AgentDispatchFence?,
        budgetIsCurrent: (@Sendable () -> Bool)?,
        routeIsCurrent: (@AgentSessionActor () -> Bool)? = nil
    ) -> AgentDispatchFence? {
        guard budgetIsCurrent != nil || routeIsCurrent != nil else { return base }
        return AgentDispatchFence(isOperatorAnnouncement: base?.isOperatorAnnouncement ?? false, {
            (base?.isCurrent() ?? true)
                && (budgetIsCurrent?() ?? true)
                && (routeIsCurrent?() ?? true)
        }, revalidate: base?.revalidate)
    }

    static func populateMonitorTurnBudget(
        _ props: inout AgentMonitorPillProps,
        bridge: AgentSessionLinkRuntimeBridge
    ) async {
        guard bridge.turnBudget.effectiveLimit() > 0 else {
            props.turnBudgetHoldsByPeerSessionID = [:]
            props.turnBudgetWarning = nil
            return
        }
        guard let sessionID = props.sessionID else { return }
        var peerIDs = Set<UUID>()
        for row in props.outbound {
            peerIDs.insert(row.targetSessionID)
        }
        for row in props.inbound {
            peerIDs.insert(row.observerSessionID)
        }
        for row in props.messagesPeers {
            peerIDs.insert(row.peerSessionID)
        }
        let holds = await bridge.turnBudget.holdsForEndpoint(
            sessionID: sessionID,
            peerSessionIDs: Array(peerIDs)
        )
        props.turnBudgetHoldsByPeerSessionID = holds.mapValues { state in
            AgentMonitorPillProps.TurnBudgetHold(
                pair: state.pair,
                used: state.used,
                limit: state.limit,
                revision: state.revision
            )
        }
        props.turnBudgetWarning = bridge.turnBudget.storageUnavailableDiagnostic
    }

    // MARK: - Linked Respond Boundary

    /// Returns true when answering this interaction resumes/continues provider work (as opposed to
    /// cancelling/stopping the turn via approval/permission `cancel`).
    static func interactionResponseContinuesProviderWork(
        interaction: AgentRunMCPSnapshot.Interaction?,
        request: AgentSessionLinkInteractionResponseRequest
    ) -> Bool {
        guard let interaction else { return true }
        switch interaction.kind {
        case .approval:
            if case let .scalar(raw) = request.payload.responseArgument,
               raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "cancel"
            {
                return false
            }
            return true
        case .question, .userInput, .mcpElicitation:
            return true
        case .hookApproval, .instruction:
            return false
        }
    }

    private static var inFlightRespondInteractionIDs: Set<UUID> = []

    final class RespondReservationBox {
        var reservedInteractionID: UUID?
    }

    /// Runs `host.agentSessionLinkRespondToPendingInteraction` under a single-winner reservation
    /// keyed by exact `interaction_id`, preventing concurrent `respond` calls on the same prompt
    /// from double-debiting before the target runtime's synchronous CAS decides the winner.
    static func runInteractionResponse(
        bridge: AgentSessionLinkRuntimeBridge,
        host: AgentSessionLinkEndpointHost,
        target: AgentSessionLinkRuntimeBridge.AuthorizedTarget,
        request: AgentSessionLinkInteractionResponseRequest,
        readOnlyApprovalToken: UUID?
    ) async -> AgentSessionLinkInteractionDisposition {
        let lease = target.lease
        var budgetFailure: AgentSessionLinkInteractionResponseOutcome?
        let reservationBox = RespondReservationBox()
        defer {
            if let reserved = reservationBox.reservedInteractionID {
                inFlightRespondInteractionIDs.remove(reserved)
            }
        }
        let outcome = await host.agentSessionLinkRespondToPendingInteraction(
            for: target.candidate,
            request: request,
            authorize: { [weak bridge] in
                guard let bridge else { return false }
                switch await authorizeInteractionResponse(
                    bridge: bridge,
                    target: target,
                    request: request,
                    readOnlyApprovalToken: readOnlyApprovalToken,
                    reservationBox: reservationBox
                ) {
                case .authorized:
                    return true
                case .turnBudgetExhausted:
                    budgetFailure = .turnBudgetExhausted
                    return false
                case .turnBudgetUnavailable:
                    budgetFailure = .turnBudgetUnavailable
                    return false
                case .unavailable, .interactionNoLongerCurrent:
                    return false
                }
            }
        )
        if let budgetFailure {
            return .responded(budgetFailure)
        }
        if case .submitted = outcome {
            bridge.recordInstruction(lease, at: bridge.now())
        }
        return .responded(outcome)
    }

    static func authorizeInteractionResponse(
        bridge: AgentSessionLinkRuntimeBridge,
        target: AgentSessionLinkRuntimeBridge.AuthorizedTarget,
        request: AgentSessionLinkInteractionResponseRequest,
        readOnlyApprovalToken: UUID?,
        reservationBox: RespondReservationBox
    ) async -> AgentSessionLinkInteractionAuthorizationOutcome {
        let lease = target.lease
        guard await bridge.managementLeaseIsStillAuthorized(lease) else { return .unavailable }
        if request.readOnlyAutoApproval {
            guard let readOnlyApprovalToken,
                  bridge.readOnlyApprovalState.tokens[lease.observer] == readOnlyApprovalToken
            else { return .unavailable }
        }
        guard bridge.turnBudget.effectiveLimit() > 0 else { return .authorized }
        // Confirm the exact interaction (including non-head queued approvals) is still pending on
        // the target before reserving or spending: if a human already answered while the
        // management lease check was awaiting, do not charge.
        guard let currentInteraction = bridge.host?.agentSessionLinkPendingInteraction(
            for: target.candidate,
            matching: request.interactionID
        ) else {
            return .interactionNoLongerCurrent
        }
        guard interactionResponseContinuesProviderWork(interaction: currentInteraction, request: request) else {
            return .authorized
        }
        // Single-winner reservation on exact `interaction_id` held until the host finishes
        // applying/rejecting the response, so two concurrent `respond` calls on the same prompt
        // cannot both debit before CAS decides the single winner.
        guard inFlightRespondInteractionIDs.insert(request.interactionID).inserted else {
            return .interactionNoLongerCurrent
        }
        reservationBox.reservedInteractionID = request.interactionID
        guard let pair = DomainAgentSessionLinkPairKey(lease.observer.sessionID, lease.target.sessionID) else {
            return .unavailable
        }
        switch await bridge.turnBudget.spendTurn(
            pair: pair,
            logicalDispatchID: "respond:\(request.interactionID.uuidString)",
            cause: .directRespond(interactionID: request.interactionID)
        ) {
        case .unlimited, .debited:
            break
        case .exhausted:
            return .turnBudgetExhausted
        case .deletedSession:
            return .unavailable
        case .unavailable:
            return .turnBudgetUnavailable
        }
        // Re-prove management lease and read-only token after the debit await.
        guard await bridge.managementLeaseIsStillAuthorized(lease) else { return .unavailable }
        if request.readOnlyAutoApproval {
            guard let readOnlyApprovalToken,
                  bridge.readOnlyApprovalState.tokens[lease.observer] == readOnlyApprovalToken
            else { return .unavailable }
        }
        return .authorized
    }

    // MARK: - Auto-Wake Admission, Debit & Local Release

    enum WakeDebitOutcome {
        case proceed(AgentSessionLinkOutboundPromptClaim)
        case exhausted
        case unavailable
    }

    /// Selects the single paying pair and immutable cause for an automatic wake when limit > 0.
    /// Returns `nil` when limit is off (zero overhead) or when the attempt is manual.
    static func selectPayingCause(
        basis: AgentSessionLinkWakeAdmissionDecision.Basis,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        admittingRoutineStatusCauses: [(reference: DomainAgentSessionLinkReference, targetSessionID: UUID)],
        observerSessionID: UUID
    ) -> (pair: DomainAgentSessionLinkPairKey, peerSessionID: UUID, cause: AgentSessionLinkTurnBudgetCause)? {
        switch basis {
        case .manual, .periodic, .oracleFinished:
            return nil
        case let .purposefulOverseerMessage(occurrence):
            guard let message = snapshot.overseerMessages.first(where: { $0.occurrence == occurrence }),
                  let pair = DomainAgentSessionLinkPairKey(observerSessionID, message.sourceSessionID)
            else { return nil }
            return (pair, message.sourceSessionID, .wakeMessage(occurrence))
        case let .purposefulAttention(occurrence):
            guard let request = snapshot.attentionRequests.first(where: { $0.occurrence == occurrence }),
                  let pair = DomainAgentSessionLinkPairKey(observerSessionID, request.targetSessionID)
            else { return nil }
            return (pair, request.targetSessionID, .wakeAttention(occurrence))
        case .routineStatusOrOverflow:
            guard let first = admittingRoutineStatusCauses.first,
                  let pair = DomainAgentSessionLinkPairKey(observerSessionID, first.targetSessionID)
            else { return nil }
            return (pair, first.targetSessionID, .wakeRoutineStatus(reference: first.reference, targetSessionID: first.targetSessionID))
        }
    }

    /// Returns true ONLY when `attempt` has already committed a turn-budget debit for this exact
    /// cause, preventing a last-credit (`N=1`) wake from self-blocking its own eligibility check
    /// without exempting any unrelated cause or pair.
    static func causeIsPaidByAttempt(
        _ cause: AgentSessionLinkTurnBudgetCause,
        attempt: AgentSessionLinkAutoWakeAttempt?
    ) -> Bool {
        attempt?.committedTurnBudgetDebit?.cause == cause
    }

    /// Evaluates whether `admission` still admits `attempt`. When `attempt` carries a committed
    /// turn-budget debit, ONLY that exact paid cause satisfies eligibility — a different lane or
    /// cause cannot rescue a snoozed/revoked paying cause.
    static func admissionSupportsAttempt(
        _ admission: AgentSessionLinkExecutionRuntime.AgentSessionLinkAutoWakeAdmission,
        attempt: AgentSessionLinkAutoWakeAttempt
    ) -> Bool {
        guard let debit = attempt.committedTurnBudgetDebit else {
            return admission.hasAdmissionBasis
        }
        switch debit.cause {
        case let .wakeMessage(occurrence):
            return admission.admittingOverseerMessageOccurrences.contains(occurrence)
        case let .wakeAttention(occurrence):
            return admission.admittingAttentionOccurrences.contains(occurrence)
        case let .wakeRoutineStatus(reference, targetSessionID):
            return admission.routineDeferredUntil == nil
                && admission.admittingRoutineStatusCauses.contains {
                    $0.reference == reference && $0.targetSessionID == targetSessionID
                }
        case .directSend, .directSteer, .directCompact, .directRespond:
            return false
        }
    }

    /// Restricts basis matching during physical acquisition and accepted replay so that once a
    /// wake carries a committed debit, ONLY the exact paid cause (never a different rendered lane
    /// or hitchhiking cause) can satisfy admission.
    static func basisMatchesPaidDebit(
        _ basis: AgentSessionLinkTurnBudgetCause,
        attempt: AgentSessionLinkAutoWakeAttempt?,
        claim: AgentSessionLinkOutboundPromptClaim
    ) -> Bool {
        guard let debit = attempt?.committedTurnBudgetDebit ?? claim.turnBudgetDebit else {
            return true
        }
        return debit.cause == basis
    }

    /// Evaluates message policy for a pending retry claim (resolving periodic wake ownership).
    static func messagePolicyForPendingClaim(
        session: AgentTabSession,
        claim: AgentSessionLinkOutboundPromptClaim
    ) -> ClaimMessagePolicy {
        let periodicAttempt = (
            session.oversight.pendingAutoWake?.isPeriodic == true
                && session.oversight.pendingAutoWake?.wakeID == claim.dispatchID.autoWakeID
        ) ? session.oversight.pendingAutoWake : nil
        return messagePolicyForClaim(
            session: session,
            effectiveID: claim.dispatchID,
            periodicAttempt: periodicAttempt
        )
    }

    /// Enforces effective message policy at baseline handoff for unaccepted pending retries and
    /// recovery paths (so enabling/tightening the limit mid-flight cannot let an unaccepted
    /// non-paying or periodic message slip through).
    static func allowsMessageAtBaselineHandoff(
        session: AgentTabSession,
        claim: AgentSessionLinkOutboundPromptClaim?,
        message: AgentSessionLinkOutboundPromptClaim.OverseerMessageComponent,
        accepted: Bool
    ) -> Bool {
        guard !accepted, let claim else { return true }
        if claim.isManualAutoWake { return true }
        let policy = messagePolicyForPendingClaim(session: session, claim: claim)
        guard policy.allowsOverseerMessages else { return false }
        if let allowedSource = policy.allowedSourceSessionID {
            return message.sourceEndpoint.sessionID == allowedSource
        }
        return true
    }

    /// Verifies that the immutable rendered claim actually carries the paying cause selected at
    /// admission (message, attention, or concrete rendered routine status row).
    static func claimContainsPayingCause(
        _ claim: AgentSessionLinkOutboundPromptClaim,
        cause: AgentSessionLinkTurnBudgetCause,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        queueEpoch: UUID?
    ) -> Bool {
        guard let passive = claim.passive,
              passive.observerEndpoint == observerEndpoint,
              queueEpoch == nil || passive.receipt.queueEpoch == queueEpoch
        else { return false }
        switch cause {
        case let .wakeMessage(occurrence):
            return claim.overseerMessage?.occurrence == occurrence
                && passive.receipt.deliveredOverseerMessageOccurrences.contains(occurrence)
        case let .wakeAttention(occurrence):
            return passive.receipt.deliveredAttentionOccurrences.contains(occurrence)
        case let .wakeRoutineStatus(reference, targetSessionID):
            return passive.receipt.deliveredStatuses.contains {
                $0.reference == reference && $0.targetEndpoint.sessionID == targetSessionID
            }
        case .directSend, .directSteer, .directCompact, .directRespond:
            return false
        }
    }

    /// Performs the single atomic debit for an automatic wake and settles any exhaustion/storage
    /// refusal cleanly on the execution runtime. Returns the bound claim on success, or `nil` if
    /// the wake was refused and cancelled.
    static func debitAndBindAutoWake(
        runtime: AgentSessionLinkExecutionRuntime,
        session: AgentTabSession,
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        claim: AgentSessionLinkOutboundPromptClaim
    ) async -> AgentSessionLinkOutboundPromptClaim? {
        switch await debitAutoWakeIfNeeded(
            runtime: runtime, session: session, wakeID: wakeID, endpoint: endpoint, claim: claim
        ) {
        case let .proceed(bound):
            return bound
        case .exhausted:
            runtime.abandonAgentSessionLinkPromptClaim(claim)
            session.oversight.autoWakeReevaluationOwed = true
            runtime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: claim.dispatchID)
            if session.oversight.pendingAutoWake?.wakeID == wakeID {
                runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .turnBudgetExhausted)
            }
            return nil
        case .unavailable:
            runtime.abandonAgentSessionLinkPromptClaim(claim)
            runtime.agentSessionLinkRecordPhysicalDispatchNotAttempted(for: session, dispatchID: claim.dispatchID)
            if session.oversight.pendingAutoWake?.wakeID == wakeID {
                runtime.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .turnBudgetUnavailable)
            }
            return nil
        }
    }

    static func applyPayingCauseSelection(
        to attempt: inout AgentSessionLinkAutoWakeAttempt,
        snapshot: AgentSessionLinkPassiveStatusNotices.Snapshot,
        admittingRoutineStatusCauses: [(reference: DomainAgentSessionLinkReference, targetSessionID: UUID)],
        observerSessionID: UUID
    ) -> Bool {
        let effectiveLimit = AgentSessionLinkRuntimeBridge.shared.turnBudget.effectiveLimit()
        attempt.admittedTurnLimit = effectiveLimit
        guard effectiveLimit > 0 else {
            attempt.payingTurnBudgetPair = nil
            attempt.payingTurnBudgetPeerSessionID = nil
            attempt.payingTurnBudgetCause = nil
            return true
        }
        guard let paying = selectPayingCause(
            basis: attempt.admissionBasis,
            snapshot: snapshot,
            admittingRoutineStatusCauses: admittingRoutineStatusCauses,
            observerSessionID: observerSessionID
        ) else { return false }
        attempt.payingTurnBudgetPair = paying.pair
        attempt.payingTurnBudgetPeerSessionID = paying.peerSessionID
        attempt.payingTurnBudgetCause = paying.cause
        return true
    }

    /// Performs the single atomic debit for an automatic wake after readiness and claim reservation,
    /// immediately before starting or resuming provider work. Never double-charges a reentry.
    static func debitAutoWakeIfNeeded(
        runtime: AgentSessionLinkExecutionRuntime,
        session: AgentTabSession,
        wakeID: UUID,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        claim: AgentSessionLinkOutboundPromptClaim
    ) async -> WakeDebitOutcome {
        guard let attempt = session.oversight.pendingAutoWake,
              attempt.wakeID == wakeID,
              !attempt.isManual,
              !attempt.isPeriodic
        else {
            return .proceed(claim)
        }
        if let existingDebit = attempt.committedTurnBudgetDebit ?? claim.turnBudgetDebit {
            let bound = runtime.agentSessionLinkPromptClaimStore.attachTurnBudgetDebit(existingDebit, to: claim) ?? claim
            return .proceed(bound)
        }
        let turnBudget = AgentSessionLinkRuntimeBridge.shared.turnBudget
        guard turnBudget.effectiveLimit() > 0 else {
            return .proceed(claim)
        }
        guard let pair = attempt.payingTurnBudgetPair,
              let cause = attempt.payingTurnBudgetCause
        else {
            // Limit was enabled after admission basis froze with no paying pair; reevaluate cleanly.
            return .exhausted
        }
        var boundClaim: AgentSessionLinkOutboundPromptClaim?
        let outcome = await turnBudget.spendTurn(
            pair: pair,
            logicalDispatchID: claim.dispatchID.rawValue,
            cause: cause,
            onDebitedBeforeRecovery: { debit in
                if var current = session.oversight.pendingAutoWake, current.wakeID == wakeID {
                    current.committedTurnBudgetDebit = debit
                    session.oversight.pendingAutoWake = current
                }
                boundClaim = runtime.agentSessionLinkPromptClaimStore.attachTurnBudgetDebit(debit, to: claim) ?? claim
            }
        )
        switch outcome {
        case .unlimited:
            return .proceed(claim)
        case let .debited(debit):
            if boundClaim == nil {
                if var current = session.oversight.pendingAutoWake, current.wakeID == wakeID {
                    current.committedTurnBudgetDebit = debit
                    session.oversight.pendingAutoWake = current
                }
                boundClaim = runtime.agentSessionLinkPromptClaimStore.attachTurnBudgetDebit(debit, to: claim) ?? claim
            }
            return .proceed(boundClaim ?? claim)
        case .exhausted:
            return .exhausted
        case .deletedSession, .unavailable:
            return .unavailable
        }
    }

    /// Synchronous local-release check for notification auto-wakes at physical acquisition and
    /// provider-input handoff (including accepted replay).
    static func validateWakeAtLocalRelease(
        claim: AgentSessionLinkOutboundPromptClaim,
        attempt: AgentSessionLinkAutoWakeAttempt?,
        isAcceptedReplay: Bool
    ) -> Bool {
        let turnBudget = AgentSessionLinkRuntimeBridge.shared.turnBudget
        guard turnBudget.effectiveLimit() > 0 else {
            return true
        }
        if claim.isManualAutoWake || attempt?.isManual == true || attempt?.isPeriodic == true {
            return true
        }
        guard let debit = attempt?.committedTurnBudgetDebit ?? claim.turnBudgetDebit else {
            return false
        }
        guard debit.logicalDispatchID == claim.dispatchID.rawValue else {
            return false
        }
        // An accepted replay or reentry cannot substitute a different cause for the committed debit.
        if let observerEndpoint = claim.observerEndpoint {
            let expectedEpoch = isAcceptedReplay ? nil : attempt?.queueEpoch
            guard claimContainsPayingCause(
                claim,
                cause: debit.cause,
                observerEndpoint: observerEndpoint,
                queueEpoch: expectedEpoch
            ) else {
                return false
            }
        }
        return true
    }

    // MARK: - Mixed-Batch Message Eligibility Policy

    struct ClaimMessagePolicy {
        let allowsOverseerMessages: Bool
        let allowedSourceSessionID: UUID?
        let isManualAutoWake: Bool
    }

    /// Determines whether queued cross-session messages may be rendered into this dispatch when
    /// `automaticLinkTurnLimit > 0`:
    /// - Limit off (`0`): unchanged (all authorized messages allowed).
    /// - Periodic wake: defer queued message text + receipt without acknowledgment.
    /// - Manual `Wake now`: allow all authorized messages without charge.
    /// - Automatic notification wake: allow at most one queued message, ONLY from the paying pair.
    /// - Proven local user turn: allow authorized pending content without charge.
    /// - External start / provider continuation / unknown provenance: defer queued messages.
    static func messagePolicyForClaim(
        session: AgentTabSession,
        effectiveID: AgentSessionLinkPromptDispatchID,
        periodicAttempt: AgentSessionLinkAutoWakeAttempt?
    ) -> ClaimMessagePolicy {
        let isManualWake = effectiveID.autoWakeID != nil
            && session.oversight.pendingAutoWake?.wakeID == effectiveID.autoWakeID
            && session.oversight.pendingAutoWake?.isManual == true
        guard !session.isExcludedFromOverseerMessages else {
            return ClaimMessagePolicy(
                allowsOverseerMessages: false,
                allowedSourceSessionID: nil,
                isManualAutoWake: isManualWake
            )
        }
        guard AgentSessionLinkRuntimeBridge.shared.turnBudget.effectiveLimit() > 0 else {
            return ClaimMessagePolicy(
                allowsOverseerMessages: true,
                allowedSourceSessionID: nil,
                isManualAutoWake: isManualWake
            )
        }
        if periodicAttempt != nil {
            return ClaimMessagePolicy(
                allowsOverseerMessages: false,
                allowedSourceSessionID: nil,
                isManualAutoWake: false
            )
        }
        if let wakeID = effectiveID.autoWakeID,
           let attempt = session.oversight.pendingAutoWake,
           attempt.wakeID == wakeID
        {
            if attempt.isManual {
                return ClaimMessagePolicy(
                    allowsOverseerMessages: true,
                    allowedSourceSessionID: nil,
                    isManualAutoWake: true
                )
            }
            if let payingPeer = attempt.payingTurnBudgetPeerSessionID {
                return ClaimMessagePolicy(
                    allowsOverseerMessages: true,
                    allowedSourceSessionID: payingPeer,
                    isManualAutoWake: false
                )
            }
            if let debit = attempt.committedTurnBudgetDebit,
               let observerID = session.activeAgentSessionID,
               let peerID = debit.pair.otherSessionID(from: observerID)
            {
                return ClaimMessagePolicy(
                    allowsOverseerMessages: true,
                    allowedSourceSessionID: peerID,
                    isManualAutoWake: false
                )
            }
            return ClaimMessagePolicy(
                allowsOverseerMessages: false,
                allowedSourceSessionID: nil,
                isManualAutoWake: false
            )
        }
        if isProvenLocalUserTurn(session) {
            return ClaimMessagePolicy(
                allowsOverseerMessages: true,
                allowedSourceSessionID: nil,
                isManualAutoWake: false
            )
        }
        return ClaimMessagePolicy(
            allowsOverseerMessages: false,
            allowedSourceSessionID: nil,
            isManualAutoWake: false
        )
    }

    /// True only when the current non-wake turn is positively identified as a local-composer user
    /// submission (active composer candidate for the current start/stop fence, or the latest item
    /// settled with `.localComposer` provenance and no pending MCP follow-up).
    static func isProvenLocalUserTurn(_ session: AgentTabSession) -> Bool {
        let currentFence = AgentRunStartStopFence(session: session)
        if session.localComposerCandidates.values.contains(where: { $0.fence == currentFence }) {
            return true
        }
        guard !session.mcpFollowUpRunPending,
              let lastItem = session.items.last,
              lastItem.kind == .user,
              lastItem.userInputOrigin == .localComposer,
              !lastItem.hasNonLocalProvenance
        else {
            return false
        }
        return true
    }

    // MARK: - Live Policy Reevaluation on Execution Runtime

    static func handleTurnBudgetLimitChanged(
        runtime: AgentSessionLinkExecutionRuntime,
        newLimit: Int
    ) {
        let turnBudget = AgentSessionLinkRuntimeBridge.shared.turnBudget
        for session in runtime.sessions.values {
            guard runtime.commands.isAvailable(), runtime.scope?.isRetiring == false,
                  session.activeAgentSessionID != nil,
                  let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID)
            else { continue }
            if newLimit > 0,
               let attempt = session.oversight.pendingAutoWake,
               !attempt.isManual,
               !attempt.isPeriodic,
               attempt.phase != .dispatching,
               attempt.phase != .cancelledBeforeDispatch,
               attempt.committedTurnBudgetDebit == nil
            {
                let becameHeld = attempt.payingTurnBudgetPair.map { turnBudget.isKnownHeld(pair: $0) } ?? true
                if attempt.admittedTurnLimit == 0 || becameHeld || turnBudget.isStorageUnavailable {
                    session.oversight.autoWakeReevaluationOwed = true
                    runtime.cancelAgentSessionLinkAutoWake(for: attempt.observerEndpoint, reason: .eligibilityLost)
                }
            }
            if let snapshot = runtime.agentSessionLinkCurrentPassiveSnapshot(for: endpoint) {
                runtime.agentSessionLinkNoteAutoWakeOpportunity(snapshot, endpoint: endpoint)
            }
        }
    }
}

// MARK: - Bridge Coordination Helpers (kept outside AgentSessionLinkRuntimeBridge*.swift)

@AgentSessionActor
extension AgentSessionLinkRuntimeBridge {
    /// Active live pairs from the bridge's in-memory bookkeeping/catalog (never walks saved links).
    func activeTurnBudgetLivePairs() -> Set<DomainAgentSessionLinkPairKey> {
        var pairs = Set<DomainAgentSessionLinkPairKey>()
        for entry in bookkeepingByReference.values {
            if let pair = DomainAgentSessionLinkPairKey(
                entry.observerEndpoint.sessionID,
                entry.targetEndpoint.sessionID
            ) {
                pairs.insert(pair)
            }
        }
        if let catalog = menuCatalog {
            for (endpoint, inputs) in catalog.inputs {
                for item in inputs.outbound.items {
                    if let pair = DomainAgentSessionLinkPairKey(endpoint.sessionID, item.targetSessionID) {
                        pairs.insert(pair)
                    }
                }
                for item in inputs.inbound.items {
                    if let pair = DomainAgentSessionLinkPairKey(endpoint.sessionID, item.observerSessionID) {
                        pairs.insert(pair)
                    }
                }
                for peer in inputs.messagesPeers {
                    if let pair = DomainAgentSessionLinkPairKey(endpoint.sessionID, peer.peerEndpoint.sessionID) {
                        pairs.insert(pair)
                    }
                }
            }
        }
        for entry in pendingSendState.entries.values {
            if let pair = DomainAgentSessionLinkPairKey(
                entry.observerEndpoint.sessionID,
                entry.targetSessionID
            ) {
                pairs.insert(pair)
            }
        }
        return pairs
    }

    func refreshTurnBudgetPresentation(forSessionIDs sessionIDs: Set<UUID>) {
        guard !isFrozenForTermination, !sessionIDs.isEmpty else { return }
        if let catalog = menuCatalog {
            let endpoints = catalog.endpoints.filter { sessionIDs.contains($0.sessionID) }
            if !endpoints.isEmpty {
                requestMonitorProjectionRefresh(forExactObserverEndpoints: endpoints)
            }
        }
    }

    func handleTurnBudgetCapacityRestored(
        pairs: Set<DomainAgentSessionLinkPairKey>,
        sessionIDs: Set<UUID>
    ) {
        guard !isFrozenForTermination else { return }
        refreshTurnBudgetPresentation(forSessionIDs: sessionIDs)
        notePendingSendTurnBudgetReleased(forPairs: pairs)
        republishPassiveNoticesForTurnBudget(sessionIDs: sessionIDs)
    }

    func handleTurnBudgetPolicyChanged(
        newLimit: Int,
        previousLimit: Int,
        recoveredFromStorageWarning: Bool = false
    ) {
        guard !isFrozenForTermination else { return }
        if let catalog = menuCatalog, !catalog.endpoints.isEmpty {
            requestMonitorProjectionRefresh(forExactObserverEndpoints: catalog.endpoints)
        }
        if recoveredFromStorageWarning || newLimit == 0 || (previousLimit > 0 && newLimit > previousLimit) {
            notePendingSendTurnBudgetReleased(forPairs: nil)
            republishPassiveNoticesForTurnBudget(sessionIDs: nil)
        }
    }

    /// Explicitly refreshes projections, parked sends, and passive wake queues across all live
    /// observers after turn-budget storage recovers from an unavailable state.
    func handleTurnBudgetStorageRecovered() {
        guard !isFrozenForTermination else { return }
        if let catalog = menuCatalog, !catalog.endpoints.isEmpty {
            requestMonitorProjectionRefresh(forExactObserverEndpoints: catalog.endpoints)
        }
        notePendingSendTurnBudgetReleased(forPairs: nil)
        republishPassiveNoticesForTurnBudget(sessionIDs: nil)
    }

    /// One-click Resume entry point called by `AgentMonitorPopoverView`.
    func resumeTurnBudget(
        pair: DomainAgentSessionLinkPairKey,
        expectedRevision: Int64,
        expectedUsed: Int
    ) async -> AgentSessionLinkTurnBudgetCoordinator.ResumeOutcome {
        guard !isFrozenForTermination else { return .unavailable }
        return await turnBudget.resumePair(
            pair: pair,
            expectedRevision: expectedRevision,
            expectedUsed: expectedUsed
        )
    }

    func notePendingSendTurnBudgetReleased(forPairs pairs: Set<DomainAgentSessionLinkPairKey>?) {
        let references = pendingSendState.entries.compactMap { reference, entry -> DomainAgentSessionLinkReference? in
            if let pairs {
                guard let pair = DomainAgentSessionLinkPairKey(
                    entry.observerEndpoint.sessionID,
                    entry.targetSessionID
                ), pairs.contains(pair) else { return nil }
            }
            return reference
        }
        for reference in references {
            notePendingSendTrigger(
                on: reference,
                releasing: AgentSessionLinkPendingSend.parkReasonsReleasedByTurnBudget
            )
        }
    }

    private func republishPassiveNoticesForTurnBudget(sessionIDs: Set<UUID>?) {
        guard let host else { return }
        for (endpoint, reducer) in passiveNoticesByObserver {
            if let sessionIDs, !sessionIDs.contains(endpoint.sessionID) { continue }
            host.agentSessionLinkPublishPassiveStatusNotices(reducer.snapshot, to: endpoint)
        }
    }
}
