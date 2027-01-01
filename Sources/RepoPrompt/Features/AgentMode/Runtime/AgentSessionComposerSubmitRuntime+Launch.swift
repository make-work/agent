import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

extension AgentSessionComposerSubmitRuntime {
    nonisolated static let staleTargetMessage = "This composer changed before the message could be sent. Please try again."

    static func withdrawPreparedInput(_ id: UUID, from session: AgentTabSession) {
        if let index = session.items.firstIndex(where: { $0.id == id }) {
            session.retireRequestTurn(id)
            _ = session.removeItem(at: index)
        }
    }

    static func recordIndeterminateApprovalSave(for session: AgentTabSession) {
        session.appendItem(.error("The approval notice's save is unconfirmed. It may already be on disk; it will not be duplicated or claimed delivered. Check this session before retrying.", sequenceIndex: session.nextSequenceIndex))
    }

    static func publishPreparedInput(
        _ row: AgentChatItem, on session: AgentTabSession, typedText: String?, recordsOptimisticInput: Bool, registersLocalOrigin: Bool
    ) -> UUID? {
        session.appendItem(row)
        if recordsOptimisticInput {
            session.composerStartCancellation?.recordOptimisticInput(row.id, typedText: typedText, on: session)
        }
        guard registersLocalOrigin, let index = session.items.indices.last else { return nil }
        return session.registerLocalComposerCandidate(itemID: row.id, at: index)
    }

    static func notePreparedInputAccepted(for session: AgentTabSession) {
        session.noteAcceptedTaskInput()
    }

    static func releaseObserverWaits(for session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity) {
        session.observerWaitRelease = (
            session.runID, session.activeRunAttemptID, AgentSessionLinkRuntimeBridge.shared.acceptLocalInput(for: endpoint)
        )
        if let owner = session.oracleBackgroundOwner, let runID = session.runID {
            OracleBackgroundInvocationRegistry.shared.releaseAttached(owner, runID: runID)
        }
    }

    static func recordPreparedInputAudit(_ row: AgentChatItem, for session: AgentTabSession) {
        session.appendAutomationAudit(.init(
            turnID: row.id, createdAt: row.timestamp, router: .disabled, autoEffort: .disabled,
            acceptedProviderRaw: session.selectedAgent.rawValue, acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw
        ))
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
    }

    static func retainLocalComposerOrigin(_ candidate: UUID?, for session: AgentTabSession) {
        session.settleLocalComposerOrigin(candidate, disposition: .retained)
    }

    static func queuePreparedFollowUp(_ instruction: AgentRunPendingInstruction, candidate: UUID?, for session: AgentTabSession) {
        session.pendingInstructions.append(instruction)
        retainLocalComposerOrigin(candidate, for: session)
    }

    static func issueCodexDispatchTicket(for session: AgentTabSession) -> UInt64 {
        session.codexDispatchSerialGate.issueTicket()
    }

    static func cancelCodexDispatchTicket(_ ticket: UInt64, for session: AgentTabSession) {
        session.codexDispatchSerialGate.cancel(ticket)
    }

    static func awaitCodexDispatchTurn(_ ticket: UInt64, for session: AgentTabSession) async -> Bool {
        await session.codexDispatchSerialGate.awaitTurn(ticket)
    }

    static func finishCodexDispatchTicket(_ ticket: UInt64, for session: AgentTabSession) {
        session.codexDispatchSerialGate.finish(ticket)
    }

    static func retainCodexRunTimer(for session: AgentTabSession) {
        session.deferredActiveAgentRunTimerRollback = nil
    }

    static func appendGoalObjective(
        _ objective: String, to session: AgentTabSession, workflow: AgentWorkflowDefinition?, local: Bool
    ) {
        session.noteAcceptedTaskInput()
        let row = AgentChatItem.user(
            objective, sequenceIndex: session.nextSequenceIndex, workflow: workflow,
            codexGoalMode: AgentCodexGoalModeMetadata(action: .setObjective), isLocalControlPlaneEcho: true
        )
        session.appendItem(row)
        if local, !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let token = session.registerLocalComposerCandidate(itemID: row.id, at: session.items.count - 1)
            // The control-plane echo is retained even if the command fails.
            retainLocalComposerOrigin(token, for: session)
        }
    }

    static func appendNativeControlResult(_ result: CodexAgentModeCoordinator.NativeSlashCommandExecutionResult, to session: AgentTabSession) {
        switch result {
        case let .succeeded(message): session.appendItem(.system(message, sequenceIndex: session.nextSequenceIndex))
        case let .failed(message): session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
        }
    }

    /// Before its first message, a provider has no conversation to compact. Answering here keeps the command
    /// from becoming that first message, and leaves a waiting handover for the real one. Where the provider's
    /// users can define `/compact` themselves, it is an ordinary message. Codex answers without a thread by itself.
    static func answersCompactBeforeFirstMessage(
        _ text: String, in session: AgentTabSession, scope: AgentSessionRuntimeStore.Scope
    ) -> Bool {
        let agent = session.selectedAgent
        let hasOwnCommand = agent == .claudeCode || agent == .codexExec || AgentProviderControlCommand.acpRuntimeAdvertisesNativeCommands(agent)
        let hasNoConversation = agent != .codexExec && session.providerSessionID?.isEmpty != false
        guard text == "/compact", hasOwnCommand,
              session.pendingHandoff.providerSwitchDelivery != nil || hasNoConversation,
              !session.runState.isActive, session.activeRunOwnership == nil, !session.terminalCommitInProgress,
              session.operationAdmissionFailureMessage == nil else { return false }
        session.appendItem(.system("Nothing to compact yet.", sequenceIndex: session.nextSequenceIndex))
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session.tabID)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        return true
    }

    struct NativeControlProgressRestoreState {
        let id: UUID
        let tabID: UUID
        let previousRunState: AgentSessionRunState
        let previousRunningStatusText: String?
        let previousRunningStatusSource: AgentTabSession.RunningStatusSource?
        let previousActiveAgentRunStartedAt: Date?
        let wasMarkedActiveInTabs: Bool
        let progressStatusText: String
    }

    static func beginNativeControlProgress(
        _ text: String, for session: AgentTabSession, wasMarkedActive: Bool
    ) -> NativeControlProgressRestoreState {
        let state = NativeControlProgressRestoreState(
            id: UUID(), tabID: session.tabID, previousRunState: session.runState,
            previousRunningStatusText: session.runningStatusText, previousRunningStatusSource: session.runningStatusSource,
            previousActiveAgentRunStartedAt: session.activeAgentRunStartedAt, wasMarkedActiveInTabs: wasMarkedActive,
            progressStatusText: text
        )
        session.nativeControlProgressID = state.id
        session.runState = .running
        session.setRunningStatus(text, source: .transport)
        return state
    }

    /// Nil means a different control operation owns the session; false means it replaced the status text.
    static func finishNativeControlProgress(_ state: NativeControlProgressRestoreState, for session: AgentTabSession) -> Bool? {
        guard session.nativeControlProgressID == state.id else { return nil }
        let progressStillDisplayed = session.runningStatusText == state.progressStatusText && session.runningStatusSource == .transport
        session.nativeControlProgressID = nil
        guard progressStillDisplayed else { return false }
        session.setRunningStatus(state.previousRunningStatusText, source: state.previousRunningStatusSource)
        if session.runState == .running { session.runState = state.previousRunState }
        if state.wasMarkedActiveInTabs { session.activeAgentRunStartedAt = state.previousActiveAgentRunStartedAt }
        return true
    }

    struct CanonicalInputRequest {
        let row: AgentChatItem
        let message: String
        let providerTaggedFiles: [AgentTaggedFileAttachment]
        let restorationDraftText: String
        let followUpDraftText: String
        let steeringDraftText: String
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?
        let steeringMessage: String?
        let skipsSlashExpansion: Bool
        let registersLocalComposerOrigin: Bool
        let consumesPreparedAttachments: Bool
        let stopFence: AgentRunStartStopFence?
        let providerSwitchPreparation: AgentProviderSwitchSendPreparation?
    }

    typealias CanonicalInputAdmission = AgentSessionMessageDelivery.Admission

    /// The claim is checked at the point the exact writer takes the input. The retained
    /// producer then uses only that writer, the Stop fence and its immutable provider payload.
    func acceptCanonicalInput(
        _ request: CanonicalInputRequest, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        onRefused: (@AgentSessionActor () -> Void)? = nil,
        rejectedPresentation: (@AgentSessionActor (String) -> Void)? = nil,
        afterAttachmentRestartStop: (@AgentSessionActor () async -> Void)? = nil,
        attachmentRestartFinished: (@AgentSessionActor () -> Void)? = nil
    ) -> CanonicalInputAdmission {
        let owner = claim.scope
        let stale = Self.staleTargetMessage
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true,
              let session = claim.cancellation.runTarget, let command = dispatchCommand(for: claim, on: session),
              let links = owner.linkExecution,
              let stop = request.stopFence ?? claim.cancellation.pendingStartFence(for: session),
              stop.permitsStart(of: session) else { return .refused(stale) }
        if let failure = session.operationAdmissionFailureMessage { return .refused(failure) }
        if let preparation = request.providerSwitchPreparation,
           !links.providerSwitchPreparationIsCurrent(preparation, session: session)
        {
            return .refused(AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
        }
        let provider = session.selectedAgent
        let model = session.selectedModelRaw
        // Only a completed transfer may return input after streaming has changed the transcript.
        var transferred = false
        return owner.messageDelivery.submit(
            publicationFailure: stale,
            publish: { () -> PreparedTurn? in
                if session.runState.isActive, session.runState != .waitingForUser {
                    owner.stream.flushPendingAssistantDelta(session)
                }
                links.agentSelfCompactCancelForAcceptedLocalInput(session)
                session.noteAcceptedTaskInput()
                var row = request.row
                row.sequenceIndex = session.nextSequenceIndex
                let handover = request.providerSwitchPreparation?.accepting(row.id, session: session)
                guard let accepted = publishCanonicalInput(
                    row, typedText: request.restorationDraftText, claim: claim, host: host, command: command,
                    registersLocalComposerOrigin: request.registersLocalComposerOrigin
                ) else { return nil }
                return PreparedTurn(
                    publication: accepted.publication, message: request.message, attachments: row.attachments,
                    taggedFiles: row.taggedFileAttachments, providerTaggedFiles: request.providerTaggedFiles,
                    userItemID: row.id, draftText: request.restorationDraftText, workflow: request.workflow,
                    workflowMutationGeneration: request.workflowMutationGeneration, anchorRollback: accepted.anchorRollback,
                    options: .init(
                        skipsSlashExpansion: request.skipsSlashExpansion, stopFence: stop,
                        localComposerCandidate: accepted.localComposerCandidate, initialUserItemID: row.id,
                        restorationDraftText: request.restorationDraftText
                    ),
                    providerSwitchPreparation: handover
                )
            },
            restore: { [self] turn, message in
                let hasFiles = !turn.attachments.isEmpty || !turn.taggedFiles.isEmpty
                let refusedSerialText = provider == .codexExec && stop.permitsStart(of: session)
                    && session.items.contains(turn.publication.item)
                return restoreUnsentInput(
                    turn, claim: claim, message: message, onRefused: onRefused, rejectedPresentation: rejectedPresentation,
                    restoreAfterStreaming: transferred && (hasFiles || refusedSerialText)
                )
            },
            record: { [self] turn, kind, message in
                recordInputDiagnostic(turn.publication, outcome: kind, message: message)
            },
            enqueue: { turn, receipt in
                guard session.selectedAgent == provider, session.selectedModelRaw == model,
                      permitsTransfer(turn.publication, claim: claim, host: host, stop: stop)
                else { return stale }

                let row = turn.publication.item
                let route = links.composerInputFollowsSwitch(session)
                    ? .followUp : links.inputRouting(for: session, hasImages: !row.attachments.isEmpty).composer
                if route == .followUp, !row.attachments.isEmpty || !row.taggedFileAttachments.isEmpty {
                    return AgentSessionAttachmentRuntime.activeSendRefusalMessage
                }
                switch route {
                case .codex, .start:
                    enqueueCanonicalStart(turn, claim: claim, host: host, stop: stop, receipt: receipt)
                case .waitingInstruction:
                    links.enqueueCanonicalWaitingInstruction(
                        command: command, text: turn.message, row: row, providerTaggedFiles: turn.providerTaggedFiles,
                        stop: stop, localComposerCandidate: turn.options.localComposerCandidate,
                        skipsSlashExpansion: request.skipsSlashExpansion, receipt: receipt
                    )
                case let .steer(steering):
                    guard links.submitActiveProviderSteering(
                        steering, session: session, wrappedText: turn.message, attachmentsToSend: row.attachments,
                        taggedFilesToSend: row.taggedFileAttachments, trimmedText: request.steeringDraftText,
                        userItem: row, localComposerCandidate: turn.options.localComposerCandidate,
                        skipsSlashExpansion: request.skipsSlashExpansion, providerTaggedFiles: turn.providerTaggedFiles,
                        originatingCommand: command
                    ) else { return stale }
                    owner.usage.enqueueUserTurnEstimate(message: turn.message, attachments: row.attachments, for: session)
                    receipt.settle(.accepted)
                case .followUp:
                    owner.usage.enqueueUserTurnEstimate(message: turn.message, attachments: row.attachments, for: session)
                    var followUp = AgentRunPendingInstruction(
                        providerText: turn.message, localDraftText: request.followUpDraftText,
                        stopFence: stop, skipsSlashExpansion: request.skipsSlashExpansion
                    )
                    followUp.peerOrigin = session.peerOrigin(ofRow: row.id)
                    followUp.rowID = row.id
                    session.pendingInstructions.append(followUp)
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                    receipt.settle(.accepted)
                case .restartClaudeForImages:
                    guard let service = owner.execution else { return stale }
                    enqueueCanonicalAttachmentRestart(
                        turn, claim: claim, host: host, stop: stop, receipt: receipt,
                        service: service, afterStop: afterAttachmentRestartStop, finished: attachmentRestartFinished
                    )
                }
                return nil
            },
            didEnqueue: { turn in
                let row = turn.publication.item
                transferred = true
                if request.consumesPreparedAttachments {
                    if session.userWorkflowSelectionMutationGeneration == request.workflowMutationGeneration {
                        session.selectedWorkflow = nil
                    }
                    let imageIDs = Set(row.attachments.map(\.id))
                    let fileIDs = Set(row.taggedFileAttachments.map(\.id))
                    session.pendingFileAttachments.removeAll { imageIDs.contains($0.id) }
                    session.pendingTaggedFileAttachments.removeAll { fileIDs.contains($0.id) }
                }
                recordCanonicalInputAcceptance(request, row: row, session: session, host: host, links: links)
                claim.cancellation.peerInput?.accepted()
                // A transcript projection can normalize the published row. Dispatch owns
                // the original payload now, so nothing reads back that representation.
                owner.presentation.bindingChanged(session)
            }
        )
    }

    private func recordCanonicalInputAcceptance(
        _ request: CanonicalInputRequest, row: AgentChatItem, session: AgentTabSession,
        host: AgentSessionRuntimeHost, links: AgentSessionLinkExecutionRuntime
    ) {
        let owner = host.scope
        session.appendAutomationAudit(.init(
            turnID: row.id, createdAt: row.timestamp,
            router: .disabled, autoEffort: .disabled,
            acceptedProviderRaw: session.selectedAgent.rawValue, acceptedModelRaw: session.selectedModelRaw,
            acceptedEffortRaw: session.selectedReasoningEffortRaw
        ))
        session.clearAgentSessionLinkWaitingOnAfterAcceptedTurn()
        owner.persistence.scheduleSave(for: session)
        releaseInputWaits(for: session, message: request.steeringMessage, host: host)
        if session.mcpControlContext != nil, session.runState == .running, !session.isMCPInstructionDispatchInProgress,
           session.selectedAgent != .codexExec, links.inputRouting(for: session, hasImages: false).activeSteering == nil
        {
            owner.mcp.signalMCPInstructionDeliveredFireAndForget(for: session)
        }
    }

    /// Local input releases an agent blocked in a wait tool, whether it is sent now or waits for an opening.
    func releaseInputWaits(for session: AgentTabSession, message: String?, host: AgentSessionRuntimeHost) {
        guard let links = host.scope.linkExecution else { return }
        if let endpoint = links.agentSessionLinkObserverEndpoint(tabID: session.tabID) {
            Self.releaseObserverWaits(for: session, endpoint: endpoint)
            links.cancelAgentSessionLinkAutoWake(for: endpoint, reason: .localUserWon)
        }
        links.wakeInputWaiters(
            session: session, message: message,
            environment: host.canonicalInputEnvironment(for: session), isManaged: false
        )
    }

    /// The exact command and user input admitted to this publication. The transcript revision
    /// qualifies rollback. Forward dispatch checks the submitted row and the writer directly.
    @AgentSessionActor
    struct CanonicalPublication {
        let attemptID: UUID
        let command: AgentSessionRuntimeStore.Command
        let membership: AgentSessionRuntimeStore.Membership
        let item: AgentChatItem
        let expectedSourceRevision: Int
        let draftGeneration: UInt64
        let workflowGeneration: UInt64

        var acceptedInputIndex: Int? {
            let items = command.writer.session.items
            guard let index = items.firstIndex(where: { $0.id == item.id }), items[index] == item else { return nil }
            return index
        }
    }

    struct PublishedInput {
        let publication: CanonicalPublication
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let localComposerCandidate: UUID?
    }

    /// Publish through the already admitted writer. Presentation supplies text and attachments;
    /// the originating session records its own row, anchor and local-input occurrence.
    private func publishCanonicalInput(
        _ item: AgentChatItem, typedText: String, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command, registersLocalComposerOrigin: Bool
    ) -> PublishedInput? {
        guard let session = claim.cancellation.runTarget,
              let publication = captureCanonicalPublication(claim: claim, host: host, command: command, item: item) else { return nil }
        let anchorRollback = claim.scope.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: item)
        session.appendItem(item)
        claim.cancellation.recordOptimisticInput(item.id, typedText: typedText, on: session)
        let localComposerCandidate: UUID? = if registersLocalComposerOrigin, publication.membership.isCurrent,
                                               let index = publication.acceptedInputIndex
        {
            session.registerLocalComposerCandidate(itemID: item.id, at: index)
        } else { nil }
        return .init(publication: publication, anchorRollback: anchorRollback, localComposerCandidate: localComposerCandidate)
    }

    private func captureCanonicalPublication(
        claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        command: AgentSessionRuntimeStore.Command, item: AgentChatItem
    ) -> CanonicalPublication? {
        let owner = claim.scope
        let session = command.writer.session
        guard owner.submissions === self, host.scope === owner, owner.executableHost === host,
              host.workspaceActivation?.isCurrent == true,
              command.isCurrent, isCurrent(claim),
              let membership = owner.membership(of: session), !session.items.contains(where: { $0.id == item.id })
        else { return nil }
        return .init(
            attemptID: claim.attempt.id,
            command: command,
            membership: membership,
            item: item,
            expectedSourceRevision: session.sourceItemsRevision &+ 1,
            draftGeneration: session.draftMutationGeneration,
            workflowGeneration: session.userWorkflowSelectionMutationGeneration
        )
    }

    /// An immutable submitted payload, not an admission or a second submission ledger.
    struct PreparedTurn {
        let publication: CanonicalPublication
        let message: String
        let attachments: [AgentFileAttachment]
        let taggedFiles: [AgentTaggedFileAttachment]
        let providerTaggedFiles: [AgentTaggedFileAttachment]
        let userItemID: UUID
        let draftText: String
        let workflow: AgentWorkflowDefinition?
        let workflowMutationGeneration: UInt64?
        let anchorRollback: AgentTurnUserAnchorRollbackState
        let options: AgentDirectRunStartOptions
        let providerSwitchPreparation: AgentProviderSwitchSendPreparation?
    }

    /// Refusal recovery consumes only the original publication evidence, not fresh admission.
    /// A changed transcript/composer is retained instead of guessing which successor bytes to undo.
    @discardableResult
    private func rollbackCanonicalPublication(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, message: String,
        beforeRestoring: (@AgentSessionActor () -> Void)? = nil, restoreAfterStreaming: Bool = false
    ) -> Bool {
        let owner = claim.scope
        let receipt = turn.publication
        let session = receipt.command.writer.session
        guard owner.submissions === self, receipt.command.writer.scope === owner, receipt.command.writer.ownsPersistentClaim,
              claim.attempt.id == receipt.attemptID,
              owner.membership(of: session)?.identity == receipt.membership.identity,
              turn.userItemID == receipt.item.id else { return false }
        // The text goes above any newer draft, so typing meanwhile does not keep the row.
        let canRemoveRow = session.userWorkflowSelectionMutationGeneration == receipt.workflowGeneration
            && session.sourceItemsRevision == receipt.expectedSourceRevision && session.items.contains(receipt.item)
        // Streaming can prevent row removal even when the provider never received the input.
        guard canRemoveRow || (restoreAfterStreaming && receipt.command.writer.isCurrent)
        else { return false }
        // A renewed handover is uncertain from the start. Only staging it means that this message was saved as sending.
        let savedHandover = turn.providerSwitchPreparation?.agent == .codexExec && session.pendingHandoff.providerSwitchDelivery == .sending
            && (session.pendingHandoff.isStagedForSend || turn.providerSwitchPreparation?.delivery == .ready)
        let handoffRevision = session.pendingHandoffRevision
        func ownsUnsentTail() -> Bool {
            guard let proof = session.pendingHandoff.providerSwitchDispatch, proof.acceptedInputID == turn.userItemID,
                  proof.dispatchID == nil, proof.runID == nil, proof.stopFence.permitsStart(of: session),
                  session.pendingHandoffRevision == handoffRevision, receipt.command.isCurrent,
                  receipt.item.kind == .user, session.items.last == receipt.item,
                  let tail = session.transcript.turns.last else { return false }
            return tail.hasOnlyItsRequest && tail.request == AgentTranscriptRequestAnchor(from: receipt.item)
        }
        guard !savedHandover || ownsUnsentTail() else { return false }
        beforeRestoring?()
        // Preserve owed user data before row removal can synchronously notify a presenter.
        let originalDraftIsStillPresent = session.draftMutationGeneration == receipt.draftGeneration
            && session.draftText == turn.draftText
        let draft = claim.cancellation.didRestoreDraft || originalDraftIsStillPresent
            ? "" : (claim.cancellation.takeOwedDraftForRecovery() ?? turn.draftText)
        if let peer = claim.cancellation.peerInput {
            owner.drafts.returnToPeer(peer, for: session)
        } else if !owner.drafts.park(
            .init(text: draft, attachments: turn.attachments, tags: turn.taggedFiles, workflow: turn.workflow, queuedID: turn.userItemID),
            for: session
        ) {
            guard owner.drafts.restoreRejectedSubmission(
                session: session, draftText: draft,
                attachments: turn.attachments, taggedFiles: turn.taggedFiles,
                workflow: turn.workflow, workflowMutationGeneration: turn.workflowMutationGeneration, message: message
            ) else { return false }
        }
        guard canRemoveRow, owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              let index = session.items.firstIndex(of: receipt.item)
        else { return false }
        owner.turnTiming.rollbackAgentTurnUserAnchor(turn.anchorRollback, session: session)
        guard owner.membership(of: session)?.identity == receipt.membership.identity,
              session.sourceItemsRevision == receipt.expectedSourceRevision,
              session.items.indices.contains(index), session.items[index] == receipt.item else { return false }
        guard !savedHandover || ownsUnsentTail() else { return false }
        session.retireRequestTurn(receipt.item.id)
        guard session.removeItem(at: index) != nil else { return false }
        guard owner.membership(of: session)?.identity == receipt.membership.identity else { return true }
        owner.presentation.requestUIRefresh(for: session, urgent: true)
        if owner.membership(of: session)?.identity == receipt.membership.identity { owner.persistence.scheduleSave(for: session) }
        return true
    }

    private func permitsTransfer(
        _ publication: CanonicalPublication, claim: AgentSessionComposerSubmitClaim,
        host: AgentSessionRuntimeHost, stop: AgentRunStartStopFence
    ) -> Bool {
        let writer = publication.command.writer
        return writer.scope === claim.scope && claim.scope.executableHost === host
            && host.workspaceActivation?.isCurrent == true && isCurrent(claim)
            && writer.session.composerStartCancellation === claim.cancellation
            && publication.membership.isCurrent && publication.command.isCurrent
            && claim.attempt.id == publication.attemptID && publication.acceptedInputIndex != nil
            && stop.permitsStart(of: writer.session)
    }

    /// Transfer to the exact session's serial gate. Once queued, the draft claim and the
    /// mutable transcript are no longer inputs to launch authority.
    @discardableResult
    private func enqueueCanonicalStart(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        stop: AgentRunStartStopFence, receipt: AgentSessionMessageDelivery.Receipt
    ) -> Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never> {
        let command = turn.publication.command
        let session = command.writer.session
        let agent = session.selectedAgent
        let ticket = agent == .codexExec ? session.codexDispatchSerialGate.issueTicket() : nil
        var fallback = ticket.map { ticket in
            AgentTabSession.CodexFallbackSubmissionContext(
                queueID: UUID(), providerText: turn.message, attachments: turn.attachments,
                taggedFileAttachments: turn.taggedFiles, draftText: turn.draftText,
                optimisticUserItemID: turn.userItemID, origin: .manual, dispatchTicket: ticket,
                stopFence: stop, isLocalUserInput: true
            )
        }
        fallback?.peerOrigin = session.peerOrigin(ofRow: turn.userItemID)
        // Active Codex input can release the composer after its immutable payload enters
        // the serial queue. An idle start still owns its pending-start claim until launch.
        claim.cancellation.admitProducer(transferringToActiveRunQueue: ticket != nil)
        return command.writer.scope.retainMessageEffect(for: session) { [self, host, fallback] in
            defer { claim.cancellation.releaseProducer() }
            var runnerOwnsComposerOrigin = false
            defer {
                if !runnerOwnsComposerOrigin {
                    session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained)
                }
            }
            if let ticket, await !session.codexDispatchSerialGate.awaitTurn(ticket) {
                let message = "The input queue stopped before sending this message."
                receipt.settle(.notDispatched(message))
                return .preDispatchRejected(message: message)
            }
            defer {
                if let ticket {
                    session.codexDispatchSerialGate.finish(ticket)
                }
            }
            guard command.isCurrent, !claim.cancellation.isWithdrawn, session.selectedAgent == agent,
                  stop.permitsStart(of: session), !Task.isCancelled
            else {
                let message = "The originating session or Stop state changed before provider dispatch."
                receipt.settle(.notDispatched(message))
                return .preDispatchRejected(message: message)
            }
            let launch = await launchCanonicalTurn(turn, host: host, stop: stop, fallback: fallback, receipt: receipt)
            runnerOwnsComposerOrigin = launch.runnerOwnsComposerOrigin
            return launch.outcome
        }
    }

    private func enqueueCanonicalAttachmentRestart(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
        stop: AgentRunStartStopFence, receipt: AgentSessionMessageDelivery.Receipt,
        service: AgentModeRunService, afterStop: (@AgentSessionActor () async -> Void)?, finished: (@AgentSessionActor () -> Void)?
    ) {
        let command = turn.publication.command
        let session = command.writer.session
        let cancelled = "This scheduled run was cancelled by Stop."
        claim.cancellation.admitProducer()
        command.writer.scope.retainMessageEffect(for: session) { [self, host] in
            defer { claim.cancellation.releaseProducer() }
            defer { session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: .retained) }
            defer { finished?() }
            guard command.isCurrent, !claim.cancellation.isWithdrawn, stop.permitsStart(of: session) else {
                receipt.settle(.notDispatched(cancelled))
                return
            }
            await service.cancelRun(tabID: session.tabID, session: session)
            await afterStop?()
            guard command.isCurrent, !claim.cancellation.isWithdrawn, session.persistentSessionBindingIdentity == stop.binding,
                  session.stopState.cancellationCount == stop.cancellationCount + 1, !Task.isCancelled
            else {
                receipt.settle(.notDispatched(cancelled))
                return
            }
            _ = await launchCanonicalTurn(
                turn, host: host, stop: AgentRunStartStopFence(session: session), fallback: nil, receipt: receipt
            )
        }
    }

    private func launchCanonicalTurn(
        _ turn: PreparedTurn, host: AgentSessionRuntimeHost, stop: AgentRunStartStopFence,
        fallback: AgentTabSession.CodexFallbackSubmissionContext?, receipt: AgentSessionMessageDelivery.Receipt
    ) async -> (outcome: CodexAgentModeCoordinator.NativeSendOutcome?, runnerOwnsComposerOrigin: Bool) {
        var options = turn.options
        options.stopFence = stop
        let startup = AgentRunStartOutcomeRecorder()
        startup.returnsUnsentMessage = true
        if turn.providerSwitchPreparation?.agent == .antigravity, let links = host.scope.linkExecution {
            startup.recoverUnwrittenProviderSwitch = { dispatchID in
                await links.providerSwitchRecoverUnwrittenDispatch(
                    session: turn.publication.command.writer.session, dispatchID: dispatchID, inputID: turn.userItemID
                ) {
                    receipt.settle(.notDispatched(AgentProviderHandover.antigravityBudgetRefusalMessage))
                }
            }
        }
        if fallback?.isLocalUserInput == true, let links = host.scope.linkExecution {
            startup.recoverRejectedCodexStart = { ownership, message, beforeTurn in
                guard turn.publication.command.isCurrent else { return }
                if turn.providerSwitchPreparation == nil {
                    if beforeTurn { receipt.settle(.notDispatched(message)) }
                    return
                }
                await links.providerSwitchRecoverRejectedCodexStart(
                    session: turn.publication.command.writer.session, ownership: ownership, inputID: turn.userItemID
                ) {
                    receipt.settle(.notDispatched(message))
                }
            }
        }
        let recoversUnwrittenProviderSwitch = startup.recoverUnwrittenProviderSwitch != nil
        let outcome = await host.startCanonicalRequest(
            command: turn.publication.command, message: turn.message, attachments: turn.attachments,
            taggedFileAttachments: turn.providerTaggedFiles, codexFallbackContext: fallback,
            options: options, outcome: startup,
            providerSwitchPreparation: turn.providerSwitchPreparation
        )
        if startup.returnedInput {
            receipt.settle(.accepted)
            return (outcome, false)
        }
        switch outcome {
        case let .preDispatchRejected(message):
            receipt.settle(.notDispatched(message))
        case .failed, .cancelled, .stale:
            receipt.settle(.deliveryUncertain("The provider did not confirm delivery of this message. Review it before resending."))
        case .sent, .queuedFallback:
            receipt.settle(.accepted)
            if turn.publication.membership.isCurrent {
                turn.publication.command.writer.session.deferredActiveAgentRunTimerRollback = nil
            }
        case nil:
            switch startup.outcome {
            case .accepted:
                // ACP startup has taken the input. The late byte check may still prove no write.
                if !recoversUnwrittenProviderSwitch { receipt.settle(.accepted) }
            case let .startFailed(message):
                receipt.settle(.notDispatched(message ?? "The provider could not start this message."))
            }
        }
        // Stamping provenance here would change the exact row that an unwritten handover can still restore.
        return (outcome, outcome == nil && recoversUnwrittenProviderSwitch && startup.outcome.didStart)
    }

    private func restoreUnsentInput(
        _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim,
        message: String, onRefused: (@AgentSessionActor () -> Void)? = nil,
        rejectedPresentation: (@AgentSessionActor (String) -> Void)?, restoreAfterStreaming: Bool = false
    ) -> Bool {
        // Pending-start Stop has already recovered the input. A late receipt cannot
        // reattach files the user removed after Stop.
        if claim.cancellation.isWithdrawn { return true }
        let session = turn.publication.command.writer.session
        if turn.publication.command.writer.ownsPersistentClaim { session.holdWaitingMessages() }
        // A run that began also ends, and its end takes care of the messages behind this one. Otherwise they go back
        // first, because each returned text goes above the last.
        let returnRest = claim.cancellation.didLaunch || session.runState.isActive ? nil : onRefused
        let restored = rollbackCanonicalPublication(
            turn, claim: claim, message: message, beforeRestoring: returnRest, restoreAfterStreaming: restoreAfterStreaming
        )
        if !restored { returnRest?() }
        session.settleLocalComposerOrigin(turn.options.localComposerCandidate, disposition: restored ? .rolledBack : .retained)
        // The message stays in the chat, where it would count as still being sent and hold up every later message and pick.
        if !restored, !claim.cancellation.didLaunch, turn.publication.command.writer.ownsPersistentClaim,
           let proof = session.pendingHandoff.providerSwitchDispatch, proof.acceptedInputID == turn.userItemID,
           proof.dispatchID == nil, proof.runOwnership == nil
        {
            // The saved chat may already say "sending". The next message makes a new handover for that.
            session.pendingHandoff.isStagedForSend = false
            session.pendingHandoff.providerSwitchDispatch = nil
        }
        if restored {
            rejectedPresentation?(message)
        }
        return restored
    }

    private func recordInputDiagnostic(_ publication: CanonicalPublication, outcome: AgentSessionMessageDelivery.DiagnosticKind, message: String) {
        let writer = publication.command.writer
        let session = writer.session
        guard writer.ownsPersistentClaim, publication.membership.isCurrent,
              session.items.contains(where: { $0.id == publication.item.id }) else { return }
        let text = "Message \(publication.item.sequenceIndex + 1). \(message)"
        session.appendItem(.system(text, sequenceIndex: session.nextSequenceIndex, recoveryDiagnostic: .init(
            reason: "agentInput", outcome: outcome.rawValue, text: text
        )))
        session.isDirty = true
        writer.scope.presentation.requestUIRefresh(for: session, urgent: true)
        writer.scope.persistence.scheduleSave(for: session)
    }

    #if DEBUG
        func test_captureCanonicalPublication(
            claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost,
            session: AgentTabSession, item: AgentChatItem
        ) -> CanonicalPublication? {
            guard let command = dispatchCommand(for: claim, on: session) else { return nil }
            return captureCanonicalPublication(claim: claim, host: host, command: command, item: item)
        }

        enum CanonicalSubmission {
            case queued(Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>)
            case refused(recovered: Bool)
        }

        func test_submitCanonicalTurn(
            _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost
        ) -> CanonicalSubmission {
            let publication = turn.publication
            let session = publication.command.writer.session
            var task: Task<CodexAgentModeCoordinator.NativeSendOutcome?, Never>?
            var recovered = false
            _ = claim.scope.messageDelivery.submit(
                publicationFailure: Self.staleTargetMessage,
                publish: { turn },
                restore: { [self] turn, message in
                    recovered = restoreUnsentInput(turn, claim: claim, message: message, rejectedPresentation: nil)
                    return recovered
                },
                record: { [self] turn, kind, message in recordInputDiagnostic(turn.publication, outcome: kind, message: message) },
                enqueue: { turn, receipt in
                    guard let stop = turn.options.stopFence ?? claim.cancellation.pendingStartFence(for: session),
                          permitsTransfer(publication, claim: claim, host: host, stop: stop) else { return Self.staleTargetMessage }
                    task = enqueueCanonicalStart(turn, claim: claim, host: host, stop: stop, receipt: receipt)
                    return nil
                },
                didEnqueue: { _ in }
            )
            if let task {
                return .queued(task)
            }
            return .refused(recovered: recovered)
        }

        func test_rollbackCanonicalPublication(
            _ turn: PreparedTurn, claim: AgentSessionComposerSubmitClaim, message: String
        ) -> Bool {
            rollbackCanonicalPublication(turn, claim: claim, message: message)
        }
    #endif
}
