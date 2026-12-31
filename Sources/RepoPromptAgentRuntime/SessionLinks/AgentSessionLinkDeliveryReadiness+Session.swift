import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptDomainRuntime

package typealias AgentSessionLinkMainPredicate = @AgentSessionActor () -> Bool
package typealias AgentSessionLinkMainVoid = @AgentSessionActor () -> Void
package typealias AgentSessionLinkDeadlineSleep = @AgentSessionActor (TimeInterval) async -> Void

@AgentSessionActor
package extension AgentSessionLinkDeliveryReadiness {
    static func providerSwitchHasOwnedCarryingAttempt(_ session: AgentTabSession) -> Bool {
        guard let delivery = session.pendingHandoff.providerSwitchDelivery,
              let proof = session.pendingHandoff.providerSwitchDispatch,
              proof.binding == session.currentRestorationBindingToken,
              proof.stopFence.permitsStart(of: session),
              delivery == .ready || session.pendingHandoff.isStagedForSend else { return false }
        if let ownership = proof.runOwnership {
            return session.isCurrentRunAttempt(ownership, expectedRunID: proof.runID)
        }
        if let wakeID = proof.autoWakeID, let attempt = session.oversight.pendingAutoWake,
           attempt.wakeID == wakeID, !attempt.isPeriodic, attempt.phase == .preparingDispatch,
           attempt.physicalOutcome == .notAttempted
        { return true }
        if let claimID = proof.composerAttemptID, session.activeComposerSubmitAttempt?.id == claimID { return true }
        if let inputID = proof.acceptedInputID {
            if session.hasLocalComposerCandidate(itemID: inputID, fence: proof.stopFence) { return true }
            // Non-local producers (session-link send, MCP resident, auto/periodic wakes) leave no
            // composer candidate, and their claim can be released before the spawned run registers
            // ownership. The durably accepted row itself is the carrying attempt until then.
            return session.items.contains { $0.id == inputID }
        }
        return false
    }

    /// The delivery that decides whether the handover can be sent. A staged handover counts as it did before its
    /// start once that is over, no provider claimed it and its message is gone, because then nothing was written.
    /// The proof of that lives in memory only. After a restart "sending" stays uncertain.
    static func providerSwitchDelivery(_ session: AgentTabSession) -> AgentProviderSwitchDelivery? {
        let handoff = session.pendingHandoff
        guard handoff.providerSwitchDelivery == .sending, handoff.isStagedForSend,
              let proof = handoff.providerSwitchDispatch, proof.dispatchID == nil,
              proof.binding == session.currentRestorationBindingToken,
              !session.runState.isActive, session.activeRunOwnership == nil,
              !providerSwitchHasOwnedCarryingAttempt(session),
              !providerSwitchNeedsReview(session, cutoff: .some(proof.cutoff))
        else { return handoff.providerSwitchDelivery }
        return proof.delivery
    }

    static func providerSwitchUnconfirmed(_ session: AgentTabSession) -> Bool {
        providerSwitchDelivery(session) == .sending && !providerSwitchHasOwnedCarryingAttempt(session)
    }

    /// Compares with the saved cutoff unless given another. A given cutoff can itself be "none": no rows are accounted for.
    static func providerSwitchNeedsReview(_ session: AgentTabSession, excluding inputID: UUID? = nil, cutoff: UUID?? = nil) -> Bool {
        guard session.pendingHandoff.providerSwitchDelivery != nil else { return false }
        // Once the carrying dispatch is physically bound, the handover is already en route to the
        // destination; input accepted after it is ordinary traffic on that run, never staleness.
        if session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil { return false }
        let ownedInputID = inputID ?? (providerSwitchHasOwnedCarryingAttempt(session) ? session.pendingHandoff.providerSwitchDispatch?.acceptedInputID : nil)
        var positions: [UUID: Int] = [:]
        var inputs: [UUID: Int] = [:]
        func record(_ id: UUID, _ sequence: Int, input: Bool) {
            positions[id] = sequence
            if input, id != ownedInputID { inputs[id] = sequence }
        }
        for turn in session.transcript.turns {
            if let request = turn.request { record(request.id, request.sequenceIndex, input: true) }
            for activity in turn.allActivities {
                record(
                    activity.id,
                    activity.sequenceIndex,
                    input: activity.itemKind == .user
                        || activity.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText
                        || activity.text == AgentChatItem.overseerCompactionRequestText
                )
            }
            for diagnostic in turn.summary?.recoveryDiagnostics ?? [] {
                record(diagnostic.id, diagnostic.sequenceIndex, input: false)
            }
        }
        for item in session.items {
            record(
                item.id,
                item.sequenceIndex,
                input: item.kind == .user
                    || item.text == AgentLaneUpdateDisplayAttribution.canonicalSystemText
                    || item.text == AgentChatItem.overseerCompactionRequestText
            )
        }
        guard let cutoffID = cutoff ?? session.pendingHandoff.sourceItemID else { return !inputs.isEmpty }
        guard let cutoff = positions[cutoffID] else { return true }
        return inputs.values.contains { $0 > cutoff }
    }

    /// Providers can cancel the live prompt to deliver a steer, which would send the handover's message twice.
    static func providerSwitchBlocksSteer(_ session: AgentTabSession, route: AgentSessionLinkManagedSteerRoute) -> Bool {
        route != .waitingInstruction && session.pendingHandoff.providerSwitchDelivery == .sending
            && providerSwitchHasOwnedCarryingAttempt(session)
    }

    /// Only a reply the carrying turn is waiting for may pass. A steer would cancel the prompt that holds the handover.
    static func providerSwitchIsInFlightOnActiveRun(_ session: AgentTabSession) -> Bool {
        session.pendingHandoff.providerSwitchDelivery == .sending
            && session.runState == .waitingForUser && session.instructionContinuation != nil
            && providerSwitchHasOwnedCarryingAttempt(session)
            && session.pendingHandoff.providerSwitchDispatch?.dispatchID != nil
    }

    static func snapshot(
        session: AgentTabSession,
        endpointMatchesGrant: Bool,
        isClosing: Bool,
        ignoresComposerSubmissionInFlight: Bool = false,
        ignoresSelfCompactRequestID: UUID? = nil
    ) -> Snapshot {
        var result = activitySnapshot(
            session: session, endpointMatchesGrant: endpointMatchesGrant, isClosing: isClosing,
            ignoresComposerSubmissionInFlight: ignoresComposerSubmissionInFlight, ignoresSelfCompactRequestID: ignoresSelfCompactRequestID
        )
        result.providerSwitchUnconfirmed = providerSwitchUnconfirmed(session)
        return result
    }

    /// Local activity uses the send queue and interaction gates without inspecting handover history or permissions.
    static func isLocallyIdle(_ session: AgentTabSession) -> Bool {
        var activity = activitySnapshot(session: session, endpointMatchesGrant: true, isClosing: false)
        // A saved installation failure still blocks sends after the work has ended.
        activity.isPreparingInitialWorktree = session.initialWorktreePreparationInProgress || session.isInstallingHandoffWorktreeBindings
        return !isTargetBusy(activity) && session.pendingCodexHookReview == nil && providerQueueIsIdle(session)
    }

    private static func activitySnapshot(
        session: AgentTabSession, endpointMatchesGrant: Bool, isClosing: Bool,
        ignoresComposerSubmissionInFlight: Bool = false, ignoresSelfCompactRequestID: UUID? = nil
    ) -> Snapshot {
        Snapshot(
            hasLoadedPersistedState: session.hasLoadedPersistedState && !session.isAwaitingWorkspaceAdoption,
            restorationReadiness: session.qualifiedRestorationReadiness,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isClosing: isClosing,
            endpointMatchesGrant: endpointMatchesGrant,
            runStateIsActive: session.runState.isActive
                || (!ignoresComposerSubmissionInFlight && providerSwitchHasOwnedCarryingAttempt(session)),
            terminalCommitInProgress: session.terminalCommitInProgress,
            mcpFollowUpRunPending: session.mcpFollowUpRunPending,
            isComposerSubmissionInFlight: ignoresComposerSubmissionInFlight
                ? false
                : session.isComposerSubmissionInFlight,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            hasCancellableComposerStart: session.composerStartCancellation?.canWithdraw(on: session) == true,
            composerStartHasLaunched: session.composerStartCancellation?.allowsActiveRunStopClassification == true,
            hasDirectFollowUps: session.hasDirectFollowUps,
            pendingInstructionCount: session.pendingInstructions.count,
            pendingACPSteeringCount: session.pendingACPSteeringInstructions.count,
            pendingClaudeSteeringCount: session.pendingClaudeSteeringInstructions.count,
            pendingOversightAutoWake: session.oversight.pendingAutoWake != nil,
            pendingSelfCompact: session.selfCompactState.blocksOverseerDelivery
                && session.selfCompactState.active?.id != ignoresSelfCompactRequestID,
            selfCompactBlocksManagedStop: session.selfCompactState.blocksManagedStop
                && session.selfCompactState.active?.id != ignoresSelfCompactRequestID,
            stopInProgress: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            backgroundCompactionSettling: session.isSettlingACPBackgroundCompaction,
            subscriptionAccountReadOnly: session.subscriptionAccountBinding.blocksProviderOperations,
            hasWaitingPrompt: session.waitingPrompt != nil,
            hasPendingAskUser: session.pendingAskUser != nil,
            hasPendingUserInputRequest: session.pendingUserInputRequest != nil,
            hasPendingApproval: session.pendingApproval != nil,
            hasPendingPermissionsRequest: session.pendingPermissionsRequest != nil,
            hasPendingMCPElicitationRequest: session.pendingMCPElicitationRequest != nil,
            hasPendingApplyEditsReview: session.pendingApplyEditsReview != nil,
            hasPendingWorktreeMergeReview: session.pendingWorktreeMergeReview != nil
        )
    }

    static func periodicWakeSessionIsIdle(_ session: AgentTabSession) -> Bool {
        evaluate(snapshot: snapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )).isReady && providerQueueIsIdle(session)
    }

    private static func providerQueueIsIdle(_ session: AgentTabSession) -> Bool {
        session.runState != .waitingForUser
            && session.instructionContinuation == nil
            && !session.hasActiveCodexHookGateOperation
            && session.codexFallbackQueue.isEmpty
            && session.codexFallbackDispatchInFlight == nil
            && session.codexFallbackHookGateOwnerBlocker == nil
    }
}
