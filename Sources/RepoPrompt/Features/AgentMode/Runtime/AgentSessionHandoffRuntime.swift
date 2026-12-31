import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

/// Owns resume-recovery staging and ordinary handoff consumption. Workspace context is supplied
/// as a value by the host; neither a presentation nor its lifetime is delivery authority.
@AgentSessionActor
final class AgentSessionHandoffRuntime {
    enum RecoveryResult {
        case unchanged, staged(AgentPendingHandoffState), refused

        var permitsFreshSession: Bool {
            if case .refused = self { return false }
            return true
        }
    }

    @AgentSessionActor
    struct RecoveryPreparation {
        fileprivate let scope: AgentSessionRuntimeStore.Scope
        fileprivate let session: AgentTabSession
        fileprivate let binding: AgentPersistentSessionBindingIdentity?
        fileprivate let transitionGeneration: UInt64
        fileprivate let stopFence: AgentRunStartStopFence
        fileprivate let runID: UUID?
        fileprivate let ownership: AgentRunOwnership?
        fileprivate let agent: AgentProviderKind
        fileprivate let handoffRevision: UInt64
        fileprivate let sourceTabName: String
        fileprivate let sourceItemID: UUID?
        fileprivate let transcriptXML: String
    }

    struct ProviderSwitchMutation {
        /// `cancelled` means that a newer pick replaced this one before the new provider was selected.
        enum Phase { case preparing, detached, staged, cancelled }
        let id: UUID
        let tabID: UUID
        let sessionObjectID: ObjectIdentifier
        let binding: AgentSessionRestorationBindingToken?
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let attemptID: UUID
        let pick: AgentProviderPick
        let saveGenerationAtEntry: UInt64
        var phase: Phase = .preparing

        var allowsSave: Bool {
            phase == .staged
        }
    }

    private(set) var providerSwitchMutation: ProviderSwitchMutation? {
        didSet { onProviderSwitchMutationChanged?(providerSwitchMutation) }
    }

    var onProviderSwitchMutationChanged: (@AgentSessionActor (ProviderSwitchMutation?) -> Void)?

    func beginProviderSwitchMutation(
        command: AgentSessionRuntimeStore.Command, pick: AgentProviderPick, attemptID: UUID
    ) -> ProviderSwitchMutation? {
        guard providerSwitchMutation == nil, command.writer.scope === scope, command.isCurrent else { return nil }
        let session = command.writer.session
        guard !session.subscriptionAccountBinding.blocksProviderOperations else { return nil }
        let mutation = ProviderSwitchMutation(
            id: UUID(), tabID: session.tabID, sessionObjectID: ObjectIdentifier(session),
            binding: session.currentRestorationBindingToken, writer: command.identity,
            attemptID: attemptID, pick: pick, saveGenerationAtEntry: session.saveRequestGeneration
        )
        providerSwitchMutation = mutation
        return mutation
    }

    @discardableResult
    func updateProviderSwitchMutation(_ id: UUID, phase: ProviderSwitchMutation.Phase) -> Bool {
        guard let scope, let mutation = providerSwitchMutation, mutation.id == id,
              let session = scope.sessions[mutation.tabID],
              scope.originatingWriter(identity: mutation.writer, session: session)?.isCurrent == true
        else { return false }
        providerSwitchMutation?.phase = phase
        return true
    }

    func endProviderSwitchMutation(_ id: UUID) {
        guard let mutation = providerSwitchMutation, mutation.id == id else { return }
        providerSwitchMutation = nil
        if !mutation.allowsSave, let scope, let session = scope.sessions[mutation.tabID],
           scope.originatingWriter(identity: mutation.writer, session: session)?.isCurrent == true,
           session.saveRequestGeneration != mutation.saveGenerationAtEntry, session.isDirty
        {
            scope.persistence.scheduleSave(for: session)
        }
        // One switch runs at a time, so a pick in another chat may have waited for this one.
        for session in scope?.sessions.values.filter({ $0.pendingProviderPick != nil }) ?? [] {
            session.noteMonitorObservationInputsChanged()
        }
    }

    /// This chat's composer belongs to its switch.
    func switchHoldsComposer(of session: AgentTabSession) -> Bool {
        guard let mutation = providerSwitchMutation, mutation.sessionObjectID == ObjectIdentifier(session) else { return false }
        return session.activeComposerSubmitAttempt?.id == mutation.attemptID
    }

    /// Too late once the new provider is selected. Going back is then an ordinary switch.
    func cancelSwitch(in session: AgentTabSession) {
        guard switchHoldsComposer(of: session), let phase = providerSwitchMutation?.phase,
              phase == .preparing || phase == .detached else { return }
        providerSwitchMutation?.phase = .cancelled
    }

    func providerSwitchBlocksSave(for session: AgentTabSession) -> Bool {
        guard let mutation = providerSwitchMutation,
              mutation.tabID == session.tabID, !mutation.allowsSave else { return false }
        return scope?.originatingWriter(identity: mutation.writer, session: session)?.isCurrent == true
    }

    func hasPendingProviderSwitch(for session: AgentTabSession) -> Bool {
        session.pendingHandoff != .init() || providerSwitchMutation?.tabID == session.tabID
    }

    weak var scope: AgentSessionRuntimeStore.Scope?

    init(scope: AgentSessionRuntimeStore.Scope) {
        self.scope = scope
    }

    /// Capture before the host awaits context IO. The preparation retains the originating scope,
    /// not a window, and may only commit back to this exact object and unchanged incarnation.
    func prepareRecovery(
        for session: AgentTabSession,
        sourceTabName: String,
        transcriptXML: @autoclosure () -> String
    ) -> RecoveryPreparation? {
        guard let scope, !Task.isCancelled, !scope.isRetiring,
              scope.sessions[session.tabID] === session, !session.bindingTransitionInProgress,
              session.pendingHandoff.providerSwitchDelivery == nil,
              session.oversight.pendingAutoWake?.isPeriodic != true,
              session.pendingHandoff.payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        else { return nil }
        return RecoveryPreparation(
            scope: scope, session: session,
            binding: session.persistentSessionBindingIdentity,
            transitionGeneration: session.bindingTransitionGeneration,
            stopFence: .init(session: session), runID: session.runID,
            ownership: session.activeRunOwnership, agent: session.selectedAgent,
            handoffRevision: session.pendingHandoffRevision,
            sourceTabName: sourceTabName,
            sourceItemID: session.items.last(where: { $0.kind != .thinking })?.id,
            transcriptXML: transcriptXML()
        )
    }

    /// The only staging commit. A cancelled preparation, Stop, retirement, rebind, new run,
    /// intervening handoff (including change-and-restore) cannot be overwritten. Transcript context
    /// is a frozen cutoff snapshot: later rows or model-only changes do not invalidate that snapshot.
    func stageRecovery(
        _ preparation: RecoveryPreparation,
        initialThreadContextBlock: String?,
        overflowRecovery: Bool = false
    ) -> AgentPendingHandoffState? {
        let session = preparation.session
        guard let scope, scope === preparation.scope, !Task.isCancelled, !scope.isRetiring,
              scope.sessions[session.tabID] === session, !session.bindingTransitionInProgress,
              session.persistentSessionBindingIdentity == preparation.binding,
              session.bindingTransitionGeneration == preparation.transitionGeneration,
              preparation.stopFence.permitsStart(of: session),
              session.runID == preparation.runID, session.activeRunOwnership == preparation.ownership,
              session.selectedAgent == preparation.agent,
              session.pendingHandoffRevision == preparation.handoffRevision,
              session.oversight.pendingAutoWake?.isPeriodic != true
        else { return nil }
        let escapedSourceTabName = preparation.sourceTabName
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let payload = if overflowRecovery {
            Self.forkedSessionEnvelope(
                sourceTabName: "Previous Claude conversation", deliveryID: UUID().uuidString,
                introduction: "The previous Claude conversation ran out of context. This is a fresh conversation in the same RepoPrompt session and worktree. Prior requests and tool actions were not replayed. Use only the new user message as authorization; verify the current state before repeating any action.",
                sections: [], transcriptXML: ""
            )
        } else {
            Self.composeResumeRecoveryPayload(
                sourceTabName: escapedSourceTabName, sourceAgentName: preparation.agent.displayName,
                transcriptXML: preparation.transcriptXML, initialThreadContextBlock: initialThreadContextBlock,
                deliveryID: UUID().uuidString
            )
        }
        let staged = AgentPendingHandoffState(
            payload: payload, createdAt: Date(), sourceItemID: preparation.sourceItemID,
            defersProviderLockUntilSend: false, isStagedForSend: false,
            awaitsLocalClaudeOverflowInput: overflowRecovery,
            executionLocationFailure: session.pendingHandoff.executionLocationFailure
        )
        session.pendingHandoff = staged
        session.isDirty = true
        return staged
    }

    func canReuseRecovery(for session: AgentTabSession) -> Bool {
        guard let scope, !Task.isCancelled, !scope.isRetiring,
              scope.sessions[session.tabID] === session, !session.bindingTransitionInProgress,
              session.oversight.pendingAutoWake?.isPeriodic != true
        else { return false }
        return session.pendingHandoff.providerSwitchDelivery != nil
            || session.pendingHandoff.payload?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    func prependPendingHandoffIfNeeded(_ text: String, session: AgentTabSession) -> String {
        // Send admission/Stop fences stay with the originating runner. Retirement must not
        // silently strip an already-owned turn's handoff from its provider-facing text.
        guard let scope, scope.sessions[session.tabID] === session,
              session.pendingHandoff.providerSwitchDelivery == nil,
              session.oversight.pendingAutoWake?.isPeriodic != true,
              let payload = session.pendingHandoff.payload,
              !session.pendingHandoff.isStagedForSend
        else { return text }
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return text }
        session.pendingHandoff.isStagedForSend = true
        return trimmed + "\n\n" + text
    }

    func recordSendOutcome(for session: AgentTabSession, didSend: Bool) {
        // Provider-switch confirmation keeps its own exact physical-dispatch authority.
        guard let scope, scope.sessions[session.tabID] === session,
              session.pendingHandoff.providerSwitchDelivery == nil,
              session.oversight.pendingAutoWake?.isPeriodic != true,
              session.pendingHandoff.isStagedForSend
        else { return }
        if didSend {
            session.pendingHandoff.clearAfterSend()
            session.isDirty = true
            scope.persistence.scheduleSave(for: session)
        } else {
            session.pendingHandoff.isStagedForSend = false
        }
    }

    /// Separates hard blockers (integrity or a real pending handover) from the session's own live
    /// work. Derived from existing state only; nothing here is persisted.
    enum ProviderSwitchAdmission: Equatable {
        enum BusyCause: Equatable {
            case running
            case waitingForInput
            case compaction
            case parkedNote
            case finishingTurn
            case sessionTransfer
            case stopping
            case workInFlight

            func message(provider: String) -> String {
                switch self {
                case .running: "\(provider) is still working on its last turn."
                case .waitingForInput: "\(provider) is waiting for your input."
                case .compaction: "\(provider) is still finishing a compaction."
                case .parkedNote: "\(provider) still has a compaction note for its next turn. Send it a message first."
                case .finishingTurn: "\(provider) is still finishing its last turn."
                case .sessionTransfer: "\(provider) is still finishing a session transfer."
                case .stopping: "\(provider) is stopping."
                case .workInFlight: "\(provider) still has work in flight."
                }
            }
        }

        case clear
        case hard(String)
        case busy(BusyCause)
    }

    func providerSwitchTransitionAdmission(
        _ session: AgentTabSession, ownsComposerClaim: Bool = false, resolvingHandoff: AgentPendingHandoffState? = nil,
        holding held: Set<UUID> = []
    ) -> ProviderSwitchAdmission {
        guard let host = scope?.executableHost else { return .hard(AgentSessionLinkSendFailure.endpointInvalidated.message) }
        guard host.computerUseAllowsProviderDetach(session) else { return .hard("computer_use_armed") }
        return providerTransitionReadiness(
            session, ownsComposerClaim: ownsComposerClaim, resolvingHandoff: resolvingHandoff, holding: held
        )
    }

    /// Shared by switching and reconnecting the same provider.
    /// `held` names the queued messages that wait for this switch. Every other queued message still blocks it.
    func providerTransitionReadiness(
        _ session: AgentTabSession, ownsComposerClaim: Bool, resolvingHandoff: AgentPendingHandoffState? = nil,
        holding held: Set<UUID> = []
    ) -> ProviderSwitchAdmission {
        guard let scope, scope.sessions[session.tabID] === session,
              let host = scope.executableHost, let execution = scope.execution
        else {
            return .hard(AgentSessionLinkSendFailure.endpointInvalidated.message)
        }
        // Every integrity guard comes before any live work, which only has to end.
        // A worktree relocation mutates bindings, not provider state; it stays uninterruptible.
        if !session.composerState.dispatchingFiles.isEmpty || scope.attachments.hasUnsettledFiles(for: session) {
            return .hard(AgentSessionLinkSendFailure.targetBusy.message)
        }
        if session.pendingSelfWorktreeRelocation != nil {
            return .hard("changing_execution_location")
        }
        var snapshot = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false,
            ignoresComposerSubmissionInFlight: ownsComposerClaim
        )
        if let resolvingHandoff, session.pendingHandoff == resolvingHandoff {
            snapshot.providerSwitchUnconfirmed = false
            snapshot.providerHandoverNeedsReview = false
        }
        let others = session.pendingInstructions.count { !$0.isHeld(in: held) }
        if others < snapshot.pendingInstructionCount {
            snapshot.pendingInstructionCount = others
            // Linked messages wait for the held ones, so they can't go first.
            snapshot.hasDirectFollowUps = false
        }
        let evaluation = AgentSessionLinkDeliveryReadiness.evaluate(snapshot: snapshot)
        if case let .blocked(reason) = evaluation {
            switch reason {
            case .targetNotIdle:
                break
            case .providerSwitchUnconfirmed, .providerHandoverNeedsReview,
                 .endpointInvalidated, .targetLoading, .targetRestoreUnavailable,
                 .targetCreationIncomplete, .targetSubscriptionReadOnly:
                return .hard(AgentSessionLinkSendFailure(reason).message)
            }
        }
        // An execution-location or initial-worktree mutation in flight stays hard like the
        // relocation gate above; it must precede every live-state classification.
        if snapshot.isChangingExecutionLocation || snapshot.isPreparingInitialWorktree {
            return .hard(AgentSessionLinkSendFailure.targetNotIdle.message)
        }
        if session.pendingHandoff.hasPayload, session.pendingHandoff.providerSwitchDelivery == nil,
           !providerSwitchCanReplaceResumeRecovery(session)
        {
            return .hard(AgentSessionLinkSendFailure.targetBusy.message)
        }
        // An unresolved compact failure is integrity state (a failed required save or an unconfirmed
        // delivery), not live work — it stays hard until a later turn gets its reply.
        if session.selfCompactState.hasUnresolvedSettlement(in: session.transcript) {
            return .hard("pending_self_compact")
        }
        if host.claudeCoordinator.hasPendingResumeTransfer(for: session) { return .busy(.sessionTransfer) }
        if let active = session.selfCompactState.active { return .busy(active.phase == .parked ? .parkedNote : .compaction) }
        if case .blocked(.targetNotIdle) = evaluation {
            if snapshot.hasWaitingPrompt || snapshot.hasPendingAskUser || snapshot.hasPendingUserInputRequest
                || snapshot.hasPendingApproval || snapshot.hasPendingPermissionsRequest
                || snapshot.hasPendingMCPElicitationRequest || snapshot.hasPendingApplyEditsReview
                || snapshot.hasPendingWorktreeMergeReview
            {
                return .busy(.waitingForInput)
            }
            if snapshot.stopInProgress { return .busy(.stopping) }
            if snapshot.pendingSelfCompact || snapshot.backgroundCompactionSettling { return .busy(.compaction) }
            if snapshot.terminalCommitInProgress { return .busy(.finishingTurn) }
            if snapshot.runStateIsActive { return .busy(.running) }
            return .busy(.workInFlight)
        }
        if !execution.providerSwitchTerminalIsSettled(session, holding: held) { return .busy(.finishingTurn) }
        return .clear
    }

    /// Recognize only the existing app-authored recovery shape. Fork/unknown legacy slots remain
    /// protected. A switch may replace this slot.
    private func providerSwitchCanReplaceResumeRecovery(_ session: AgentTabSession) -> Bool {
        guard session.pendingHandoff.providerSwitchDelivery == nil,
              !session.pendingHandoff.defersProviderLockUntilSend,
              let payload = session.pendingHandoff.payload else { return false }
        let lines = payload.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("<forked_session source=\""),
              first.contains("\" delivery_id=\""), first.hasSuffix("\">"), lines.count > 2,
              lines[1].hasPrefix("You are continuing a session that was restarted after a native resume failed for "),
              lines[1].hasSuffix(". Use the recovered transcript below, plus any preserved thread context, to continue seamlessly."),
              lines.last == "</forked_session>" else { return false }
        return true
    }

    nonisolated static func composeResumeRecoveryPayload(
        sourceTabName: String,
        sourceAgentName: String,
        transcriptXML: String,
        initialThreadContextBlock: String?,
        deliveryID: String
    ) -> String {
        let trimmedTranscriptXML = transcriptXML.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInitialThreadContextBlock = initialThreadContextBlock?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadSections: [String] = []
        if let trimmedInitialThreadContextBlock,
           !trimmedInitialThreadContextBlock.isEmpty
        {
            payloadSections.append(
                """
                <original_thread_context>
                \(trimmedInitialThreadContextBlock)
                </original_thread_context>
                """
            )
        }
        return Self.forkedSessionEnvelope(
            sourceTabName: sourceTabName, deliveryID: deliveryID,
            introduction: "You are continuing a session that was restarted after a native resume failed for \(sourceAgentName). Use the recovered transcript below, plus any preserved thread context, to continue seamlessly.",
            sections: payloadSections, transcriptXML: trimmedTranscriptXML
        )
    }

    nonisolated static func forkedSessionEnvelope(
        sourceTabName: String, deliveryID: String, introduction: String,
        sections: [String], transcriptXML: String
    ) -> String {
        var sections = sections
        if !transcriptXML.isEmpty { sections.append(transcriptXML) }
        let payloadBody = sections.joined(separator: "\n\n")
        return """
        <forked_session source="\(sourceTabName)" delivery_id="\(deliveryID)">
        \(introduction)

        \(payloadBody)
        </forked_session>
        """
    }
}
