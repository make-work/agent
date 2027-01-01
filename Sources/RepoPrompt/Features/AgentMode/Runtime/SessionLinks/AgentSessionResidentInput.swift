import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

// The one send step for client input to a session the app owns. An open window and a detached
// host both arrive here after proving the target is theirs. This file never picks a target,
// loads a session or opens a window.

/// Holds no state. The runtime it wraps still owns admission, the transcript row and dispatch.
@AgentSessionActor
struct AgentSessionResidentInput {
    let runtime: AgentSessionLinkExecutionRuntime

    typealias TargetCheck = @AgentSessionActor () -> Bool

    /// What the caller's surface owns. Everything else about a send is the same with or without a
    /// window. Closures may be kept by the session's follow-up queue, so they must not retain it.
    struct Context {
        let environment: @AgentSessionActor () async -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment?
        let claimIdleTurn: @AgentSessionActor () async -> AgentSessionComposerSubmitClaim?
        /// Re-reads ownership that the synchronous target check cannot see. Nil when that check
        /// is already complete.
        var revalidate: (@AgentSessionActor () async -> Bool)?
        /// A creation prompt must never steer or queue behind another writer's input.
        var firstTurnOnly = false
    }

    /// Named command for one Direct-Send submission carrying request identity and delivery timing.
    struct DirectSendCommand {
        let session: AgentTabSession
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let incarnation: AgentsMapDirectSend.Target
        let requestID: UUID
        let text: String
        var when: AgentsMapDirectSend.SubmitWhen?
        let writer: AgentSessionRuntimeStore.Command
        let externalInputMetadata: AgentExternalInputMetadata
        let context: Context
        let targetIsCurrent: TargetCheck
    }

    /// Named command for one resident input submission against a verified target session.
    struct SubmitCommand {
        let session: AgentTabSession
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let displayText: String
        let frame: String
        let workflow: AgentWorkflowDefinition?
        let attachments: [AgentFileAttachment]
        let externalInputMetadata: AgentExternalInputMetadata?
        let originatingCommand: AgentSessionRuntimeStore.Command?
        let context: Context
        var queuedMessageID: UUID?
        var when: AgentsMapDirectSend.SubmitWhen?
        let targetIsCurrent: TargetCheck
    }

    enum Outcome {
        case refused(AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code, legacy: String)
        case active(AgentSessionLinkManagedSteerRoute, AgentSessionLinkManagedSteerOutcome, itemID: UUID?)
        case idle(AgentSessionLinkSendTransactionOutcome, itemID: UUID?)
    }

    private func hasProtectedResidentPrompt(_ session: AgentTabSession) -> Bool {
        session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil
            || runtime.scope?.mcp.mcpPendingInteraction(for: session).map { $0.kind != .instruction } == true
    }

    private func hasDirectSendProtectedPrompt(_ session: AgentTabSession, includesHookGateOperation: Bool = true) -> Bool {
        hasProtectedResidentPrompt(session)
            || (includesHookGateOperation && session.hasActiveCodexHookGateOperation)
            || !session.queuedUserInputRequests.isEmpty
            || !session.queuedMCPElicitationRequests.isEmpty
            || (session.runState == .waitingForUser && session.instructionContinuation == nil)
    }

    private func residentAdmission(
        _ session: AgentTabSession,
        direct: Bool,
        draining: Bool = false,
        when: AgentsMapDirectSend.SubmitWhen? = nil
    ) -> AgentSessionLinkSteerAdmission {
        let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )
        let admission = AgentSessionLinkSteerAdmission.evaluate(
            readiness: draining ? readiness.forDirectFollowUp : readiness.forNewMessage,
            runStateIsActive: session.runState.isActive, pendingPromptExists: false,
            route: runtime.agentSessionLinkManagedSteerRoute(for: session)
        )
        if direct, !draining, when == .afterTurn,
           session.runState == .running || session.runState == .waitingForUser || session.hasDirectFollowUps
        {
            switch admission {
            case .blocked(.providerSwitchUnconfirmed), .blocked(.providerHandoverNeedsReview):
                return admission
            default:
                break
            }
            if session.runState == .waitingForUser || session.directFollowUpQueueIsFull
                || readiness.stopInProgress || readiness.isChangingExecutionLocation
                || readiness.isPreparingInitialWorktree
            {
                return .blocked(.targetBusy)
            }
            return .steer(.acpQueued)
        }
        guard direct, !draining, session.hasDirectFollowUps, session.selectedAgent.acpProviderID != nil else {
            return admission
        }
        // A queued answer cannot run until the instruction wait ends.
        if session.runState == .waitingForUser || session.directFollowUpQueueIsFull { return .blocked(.targetBusy) }
        // The queue itself and the head's composer claim are expected while saving.
        guard admission == .blocked(.targetBusy), !readiness.stopInProgress,
              !readiness.isChangingExecutionLocation, !readiness.isPreparingInitialWorktree else { return admission }
        return .steer(.acpQueued)
    }

    private static func agentsMapProviderRefusal(
        _ provider: AgentProviderKind?
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        guard let provider,
              provider == .codexExec || provider.usesClaudeNativeRuntime || provider.acpProviderID != nil
        else { return (.busy, .notSendable) }
        return nil
    }

    /// Why a direct send would be refused right now. Reads live state only.
    func refusal(
        for session: AgentTabSession
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        if hasDirectSendProtectedPrompt(session) {
            return (.needsApproval, .protectedPrompt)
        }
        if session.isAwaitingWorkspaceAdoption {
            return (.closedOrMissing, .targetUnavailable)
        }
        if session.subscriptionAccountBinding.blocksProviderOperations {
            return (.busy, .notSendable)
        }
        if let refusal = Self.agentsMapProviderRefusal(session.selectedAgent) { return refusal }
        switch residentAdmission(session, direct: true) {
        case .blocked:
            if case .blocked = residentAdmission(session, direct: true, when: .afterTurn) {
                return (.busy, .notSendable)
            }
            return nil
        default:
            return nil
        }
    }

    /// Settles one direct send into its wire receipt. The caller's ledger owns idempotency.
    func submitDirectSend(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        incarnation: AgentsMapDirectSend.Target, requestID: UUID, text: String,
        when: AgentsMapDirectSend.SubmitWhen? = nil,
        writer: AgentSessionRuntimeStore.Command, externalInputMetadata: AgentExternalInputMetadata,
        context: Context, targetIsCurrent: @escaping TargetCheck
    ) async -> AgentsMapDirectSend.Response {
        await perform(DirectSendCommand(
            session: session, endpoint: endpoint, incarnation: incarnation, requestID: requestID,
            text: text, when: when, writer: writer, externalInputMetadata: externalInputMetadata,
            context: context, targetIsCurrent: targetIsCurrent
        ))
    }

    func perform(_ command: DirectSendCommand) async -> AgentsMapDirectSend.Response {
        let session = command.session
        let endpoint = command.endpoint
        let incarnation = command.incarnation
        let requestID = command.requestID
        let text = command.text
        let when = command.when
        let writer = command.writer
        let externalInputMetadata = command.externalInputMetadata
        let context = command.context
        let targetIsCurrent = command.targetIsCurrent
        let frame = AgentModeViewModel.externalClientMessageFrame(
            text,
            context: externalInputMetadata.context,
            connected: externalInputMetadata.origin == .connectedAgentsMap
        )
        guard let receipt = AgentSessionRuntimeStore.WriterReceipt(writer) else {
            return AgentsMapDirectSendService.refusal(
                .submit(id: requestID, target: incarnation, text: text, when: when), status: .closedOrMissing, code: .targetChanged
            )
        }
        let outcome = await perform(SubmitCommand(
            session: session, endpoint: endpoint, displayText: text, frame: frame,
            workflow: nil, attachments: [], externalInputMetadata: externalInputMetadata,
            originatingCommand: writer, context: context, when: when,
            targetIsCurrent: { [weak session] in
                guard let session else { return false }
                return targetIsCurrent() && receipt.disposition(for: session) == .current
            }
        ))

        func result(
            _ status: AgentsMapDirectSend.Status, reason: AgentsMapDirectSend.Reason? = nil,
            itemID: UUID? = nil, admitted: Bool = false, accepted: Bool = false, persisted: Bool = false, dispatched: Bool = false
        ) -> AgentsMapDirectSend.Response {
            .receipt(
                id: requestID, status: status, accepted: accepted, persisted: persisted, dispatched: dispatched,
                transcriptItemID: itemID?.uuidString, target: admitted ? incarnation : nil, reason: reason
            )
        }

        switch outcome {
        case let .refused(status, code, _):
            return result(status, reason: .init(code))
        case let .active(.acpQueued, .delivered(.providerPromptWritten), itemID?) where externalInputMetadata.origin == .connectedAgentsMap:
            return result(.sent, itemID: itemID, admitted: true, accepted: true, dispatched: true)
        case let .active(_, .delivered(state), itemID):
            switch state {
            case .queuedFollowUp, .queuedInterrupt:
                return result(.queued, itemID: itemID, admitted: true, accepted: true)
            case .steered, .runStarted, .deliveredToWaitingInstruction:
                return result(.sent, itemID: itemID, admitted: true, accepted: true, dispatched: true)
            case .providerPromptWritten, .persisted, .runStartFailed:
                return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
            }
        case .active(_, .notAccepted, nil):
            return result(.busy, reason: .init(.notSendable))
        case let .active(_, _, itemID):
            // A steer with an appended row schedules the initial save. A withdrawal that only schedules
            // its compensating save cannot prove the row never became durable.
            return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
        case let .idle(.delivered(delivery), _):
            let status: AgentsMapDirectSend.Status
            let reason: AgentsMapDirectSend.Reason?
            switch delivery.physicalDispatch {
            case .dispatched: (status, reason) = (.sent, nil)
            case .queued: (status, reason) = (.queued, nil)
            case .unconfirmed: (status, reason) = (.error, .init(.outcomeUnknown, acceptanceUnknown: true))
            case .notAttempted, nil: (status, reason) = (.error, .init(.dispatchFailed))
            }
            return result(
                status, reason: reason, itemID: delivery.targetItemID, admitted: true, accepted: true,
                persisted: true, dispatched: status == .sent
            )
        case let .idle(.blocked(failure), itemID):
            switch failure {
            case .persistenceFailed: return result(.error, reason: .init(.persistenceFailed), admitted: true)
            case .persistenceIndeterminate:
                return result(.error, reason: .init(.outcomeUnknown, acceptanceUnknown: true), itemID: itemID, admitted: true)
            default:
                if !targetIsCurrent() || !writer.isCurrent {
                    return result(.closedOrMissing, reason: .init(.targetChanged))
                }
                if hasDirectSendProtectedPrompt(session) {
                    return result(.needsApproval, reason: .init(.protectedPrompt))
                }
                return result(.busy, reason: .init(.notSendable))
            }
        }
    }

    func submit(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity, displayText: String,
        frame: String, workflow: AgentWorkflowDefinition?, attachments: [AgentFileAttachment],
        externalInputMetadata: AgentExternalInputMetadata?,
        originatingCommand: AgentSessionRuntimeStore.Command?,
        context: Context,
        queuedMessageID: UUID? = nil,
        when: AgentsMapDirectSend.SubmitWhen? = nil,
        targetIsCurrent: @escaping TargetCheck
    ) async -> Outcome {
        await perform(SubmitCommand(
            session: session, endpoint: endpoint, displayText: displayText, frame: frame,
            workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
            originatingCommand: originatingCommand, context: context, queuedMessageID: queuedMessageID,
            when: when, targetIsCurrent: targetIsCurrent
        ))
    }

    func perform(_ command: SubmitCommand) async -> Outcome {
        let session = command.session
        let endpoint = command.endpoint
        let displayText = command.displayText
        let frame = command.frame
        let workflow = command.workflow
        let attachments = command.attachments
        let externalInputMetadata = command.externalInputMetadata
        let originatingCommand = command.originatingCommand
        let context = command.context
        let queuedMessageID = command.queuedMessageID
        let when = command.when
        let targetIsCurrent = command.targetIsCurrent
        let busy = Outcome.refused(.busy, .notSendable, legacy: AgentModeViewModel.mcpResidentBusyError)
        guard !session.isAwaitingWorkspaceAdoption else { return busy }
        if let failure = session.restorationAdmissionFailureMessage {
            return .refused(.closedOrMissing, .targetUnavailable, legacy: failure)
        }
        guard targetIsCurrent(), runtime.sessions[session.tabID] === session else {
            return .refused(.closedOrMissing, .targetChanged, legacy: AgentModeViewModel.mcpResidentTargetError)
        }
        do {
            try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(session)
        } catch let error as MCPError {
            return .refused(.busy, .notSendable, legacy: error.localizedDescription)
        } catch {
            return busy
        }
        let protectedPrompt = originatingCommand == nil
            ? hasProtectedResidentPrompt(session) : hasDirectSendProtectedPrompt(session)
        guard !protectedPrompt else {
            return .refused(.needsApproval, .protectedPrompt, legacy: AgentModeViewModel.mcpResidentProtectedError)
        }
        if originatingCommand != nil, let (status, code) = Self.agentsMapProviderRefusal(session.selectedAgent) {
            return .refused(status, code, legacy: AgentModeViewModel.mcpResidentBusyError)
        }
        let drainingDirectSend = queuedMessageID != nil
        let admission = residentAdmission(
            session, direct: originatingCommand != nil, draining: drainingDirectSend, when: when
        )
        if context.firstTurnOnly {
            guard case .idleTurn = admission, session.items.isEmpty, !session.hasDirectFollowUps else { return busy }
        }
        if !attachments.isEmpty {
            guard case .idleTurn = admission else {
                return .refused(.busy, .notSendable, legacy: "Wait for the current run to finish before sending attachments.")
            }
        }
        // Only a connected Map may join a live prompt. Keep explicit Queue and its successors in order.
        let phase = session.acpSteeringAttemptLedger?.phase
        let steerMap = originatingCommand != nil && admission == .steer(.acpQueued) && when == nil
            && externalInputMetadata?.origin == .connectedAgentsMap && !session.hasDirectFollowUps
            && session.steersWithoutInterrupting && (phase == .starting || phase == .ready)
            && !AgentSessionLinkDeliveryReadiness.providerSwitchBlocksSteer(session, route: .acpQueued)
        let attemptID = session.activeRunAttemptID
        let directSendFence: TargetCheck? = if originatingCommand != nil {
            { [weak runtime = runtime, weak session] in
                guard let runtime, let session else { return false }
                // A first-turn launch installs its own hook gate even when there is no review.
                // Actual pending reviews are always protected, including this launch's own review.
                return targetIsCurrent()
                    && (!steerMap || (session.activeRunAttemptID == attemptID && session.steersWithoutInterrupting))
                    && runtime.sessions[session.tabID] === session
                    && !Self(runtime: runtime).hasDirectSendProtectedPrompt(session, includesHookGateOperation: false)
            }
        } else {
            nil
        }
        if drainingDirectSend {
            guard case .idleTurn = admission else { return busy }
        } else if let originatingCommand, !steerMap,
                  when == .afterTurn || session.selectedAgent.acpProviderID != nil
        {
            if admission == .steer(.acpQueued) {
                guard let writer = AgentSessionRuntimeStore.WriterReceipt(originatingCommand) else { return busy }
                let stop = AgentRunStartStopFence(session: session)
                let provider = session.selectedAgent
                // A checkout switch cancels the run without replacing the writer or stopping its queue.
                let checkout = session.worktreeBindings
                let message = AgentChatItem.user(displayText, attachments: attachments, externalInputMetadata: externalInputMetadata)
                let queued = session.enqueueDirectFollowUp(message) { [weak runtime = runtime, weak session] in
                    guard let runtime, let session, let owner = runtime.scope else { return }
                    // Shutdown joins this producer even if it has already handed the queue entry to the transcript.
                    await owner.retainMessageEffect(for: session) {
                        let stillOpen = await context.revalidate?() ?? true
                        var outcome = busy
                        if stillOpen, stop.permitsQueuedDelivery(to: session), writer.disposition(for: session) == .current,
                           let command = runtime.admit(endpoint: endpoint), command.writer.session === session
                        {
                            outcome = await Self(runtime: runtime).submit(
                                session: session, endpoint: endpoint, displayText: displayText, frame: frame,
                                workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
                                originatingCommand: command, context: context, queuedMessageID: message.id, when: nil
                            ) { [weak session] in
                                guard let session else { return false }
                                return targetIsCurrent() && session.selectedAgent == provider && session.worktreeBindings == checkout
                                    && stop.permitsQueuedDelivery(to: session)
                            }
                        }
                        guard writer.disposition(for: session) != .claimLost else { return }
                        let recovery = owner.drafts.makeRunHooks()
                        let checkoutChanged = session.worktreeBindings != checkout
                        switch outcome {
                        case .active: return
                        case let .idle(.delivered(delivery), _):
                            guard delivery.deliveryState == .persisted || delivery.physicalDispatch == .notAttempted else { return }
                            session.withdrawUnsentRows([delivery.targetItemID], recoveringWith: recovery, checkoutChanged: checkoutChanged)
                        case .idle(.blocked, .some):
                            // After append the transaction either restored the draft or retained the uncertain row.
                            return
                        case .refused, .idle(.blocked, nil):
                            // Stop or retirement may already have taken the head during revalidation.
                            guard session.takeDirectFollowUp(message.id) else { return }
                            let waiting = checkoutChanged ? session.takeDirectFollowUps() : []
                            session.recoverUndeliveredMessages([message] + waiting, with: recovery, checkoutChanged: checkoutChanged)
                        }
                        runtime.scheduleSave(for: session)
                        runtime.requestUIRefresh(tabID: session.tabID, urgent: true)
                    }.value
                }
                guard queued else { return busy }
                if when != .afterTurn, externalInputMetadata?.origin == .connectedAgentsMap {
                    AgentSessionComposerSubmitRuntime.releaseObserverWaits(for: session, endpoint: endpoint)
                    // The queue delivers it. The wake only ends the child wait, and shows this run no text.
                    if let environment = await context.environment(), session.activeRunAttemptID == attemptID {
                        runtime.wakeInputWaiters(session: session, message: frame, environment: environment, isManaged: true)
                    }
                }
                if let draft = message.agentsMapDraft {
                    let origin = originatingCommand.writer
                    session.isDirty = true
                    origin.scope.drafts.keepCopy(draft, for: session)
                    Task { [runtime] in _ = await runtime.flushSaveRequired(writer: origin) }
                }
                return .active(.acpQueued, .delivered(.queuedFollowUp), itemID: nil)
            }
        }
        guard let environment = await context.environment() else { return busy }
        if steerMap, session.hasDirectFollowUps || residentAdmission(session, direct: true) != admission { return busy }
        switch admission {
        case let .blocked(failure):
            switch failure {
            case .providerSwitchUnconfirmed, .providerHandoverNeedsReview:
                return .refused(
                    .busy, .notSendable,
                    legacy: "Task input not submitted: provider switch pending. \(failure.message)"
                )
            default: return busy
            }
        case let .steer(route):
            let sink = AgentSessionLinkManagedSteerSink()
            let turn = AgentNoncomposerTurn(
                endpoint: endpoint, providerText: frame, externalInputMetadata: externalInputMetadata, sink: sink
            )
            guard runtime.submitNoncomposerSteer(
                tabID: session.tabID, session: session, displayText: displayText,
                turn: turn, route: route, workflow: workflow,
                environment: directSendFence.map { environment.requiring($0, for: route, revalidating: context.revalidate) } ?? environment,
                originatingCommand: originatingCommand
            ) else { return busy }
            // A CLI timeout ends response waiting, not the app's in-flight reservation.
            let outcome = await sink.awaitOutcome(
                timeoutSeconds: originatingCommand == nil
                    ? AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcomeTimeoutSeconds : nil
            )
            // A save during preparation kept the message as a draft. Persist the settled row or withdrawal.
            if steerMap, originatingCommand?.isCurrent == true {
                session.isDirty = true
                runtime.scheduleSave(for: session)
            }
            return .active(route, outcome, itemID: sink.appendedItemID)
        case .idleTurn:
            guard let claim = await context.claimIdleTurn() else { return busy }
            let stopFence = AgentRunStartStopFence(session: session)
            if !drainingDirectSend, let failure = await runtime.scope?.handoff.renewUnconfirmedProviderSwitch(for: session, isCurrent: {
                targetIsCurrent() && directSendFence?() ?? true
                    && runtime.composerSubmitClaimIsCurrent(claim) && stopFence.permitsStart(of: session)
            }) {
                runtime.releaseComposerSubmitClaim(claim)
                return .idle(.blocked(failure), itemID: nil)
            }
            let housekeeping = await W25WorkflowAvailability.housekeeping(
                routeToolSupport: runtime.scope?.executableHost?.effectiveWorkflowRouteToolSupport ?? .unrestricted,
                enabled: environment.settings.sessionSettings().showBuiltInWorkflowCleanupGuidance
            )
            let payload = AgentSessionLinkMessageEnvelope.providerPayload(
                envelope: frame, workflow: workflow,
                housekeeping: housekeeping
            )
            var itemID: UUID?
            let outcome = await runtime.persistAndStartNoncomposerTurn(
                session: session, tabID: session.tabID, workspaceID: endpoint.workspaceID,
                claim: claim, displayText: displayText, providerMessage: payload, workflow: workflow,
                attribution: nil, externalInputMetadata: externalInputMetadata, queuedMessageID: queuedMessageID, stopFence: stopFence,
                attachments: attachments, renewedSwitch: !drainingDirectSend,
                revalidateBeforeDispatch: context.revalidate.map { revalidate in
                    { guard await revalidate() else { throw AgentHostWorkspaceResources.Failure.contextChanged } }
                },
                // Environment, composer claim and provider preparation can all suspend before append.
                appendIsCurrent: {
                    !context.firstTurnOnly || (
                        session.items.isEmpty && !session.runState.isActive && !session.hasDirectFollowUps
                            && runtime.composerSubmitClaimIsCurrent(claim)
                    )
                },
                externalInputFence: directSendFence.map {
                    AgentDispatchFence(preservesModelSelection: context.firstTurnOnly, $0, revalidate: context.revalidate)
                },
                noteAppended: { itemID = $0 }
            ) {
                guard targetIsCurrent(), directSendFence?() ?? true,
                      runtime.composerSubmitClaimIsCurrent(claim), stopFence.permitsStart(of: session) else { return false }
                let readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                    session: session, endpointMatchesGrant: true, isClosing: false,
                    ignoresComposerSubmissionInFlight: true
                )
                return AgentSessionLinkDeliveryReadiness.failure(snapshot: drainingDirectSend ? readiness.forDirectFollowUp : readiness.forNewMessage) == nil
            }
            return .idle(outcome, itemID: itemID)
        }
    }
}
