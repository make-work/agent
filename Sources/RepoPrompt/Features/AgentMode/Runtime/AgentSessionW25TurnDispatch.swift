import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    /// The sync compatibility entrance still composes window callbacks. Actor-owned dispatch,
    /// receipts and rollback never move into the presenter.
    struct W25EndpointIdentity: Equatable {
        let windowID: Int
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let persistentBindingGeneration: UUID?
        let bindingTransitionGeneration: UInt64

        init(_ endpoint: DomainAgentSessionLinkEndpointIdentity) {
            windowID = endpoint.windowID
            workspaceID = endpoint.workspaceID
            tabID = endpoint.tabID
            sessionID = endpoint.sessionID
            persistentBindingGeneration = endpoint.persistentBindingGeneration
            bindingTransitionGeneration = endpoint.bindingTransitionGeneration
        }
    }

    struct W25PreparedTurnBridge {
        let includeCleanupGuidance: Bool
        let staleMessage: String
        let workspaceID: @AgentSessionActor () -> UUID?
        let presenterIsCurrent: @Sendable () async -> Bool
        let liveWorkspaceID: @Sendable () async -> UUID?
        let publishWorkflowAsync: @Sendable (UUID, AgentWorkflowDefinition?) async -> Void
        let interviewFirst: @AgentSessionActor () -> Bool
        let clearInterviewFirst: @Sendable () -> Void
        let publishWorkflow: @Sendable (UUID, AgentWorkflowDefinition?) -> Void
        let autoSelect: @Sendable (UUID, String, [AgentTaggedFileAttachment]) -> Void
        let makeTarget: @AgentSessionActor (UUID, AgentTabSession) -> AgentComposerSubmitTarget?
        let claim: @AgentSessionActor (AgentComposerSubmitAttempt) -> AgentSessionComposerSubmitClaimResult
        let recordResult: @Sendable (W25TurnSubmissionResult, AgentSessionComposerSubmitClaim?) -> Void
        let providerInput: @AgentSessionActor () -> AgentSessionProviderInputRuntime
        let workspacePaths: @Sendable () async -> [String]
        let workspaceSource: @Sendable (UUID?, AgentTabSession?) async -> AgentSessionProviderInputRuntime.WorkspaceSource?
        let hasMCPServer: @Sendable () async -> Bool
        let wakeControlledWaiters: @AgentSessionActor (AgentTabSession, String?, AgentSessionRuntimeStore.Scope) -> Void
        let legacyEndpoint: @Sendable (UUID, UUID) async -> W25EndpointIdentity?
        let start: @Sendable (
            UUID, String, [AgentFileAttachment], [AgentTaggedFileAttachment], AgentTabSession.CodexFallbackSubmissionContext?,
            AgentWorkflowDefinition?, AgentDirectRunStartOptions, AgentRunStartOutcomeRecorder?, AgentProviderSwitchSendPreparation?
        ) async -> CodexAgentModeCoordinator.NativeSendOutcome?
        let cancelForRestart: @Sendable (UUID) async -> Void
        let beforeAdmission: (@Sendable (AgentTabSession) async -> Void)?
        let afterTaggedPreparation: (@Sendable (AgentTabSession) async -> Void)?
        let afterAttachmentRestartStop: (@Sendable () async -> Void)?
        let attachmentRestartFinished: (@Sendable () async -> Void)?
        let initializeLegacyRunService: @AgentSessionActor () -> Void
        let codexLog: @Sendable (String) -> Void
        let steeringLog: @Sendable (String) -> Void
    }

    func w25ActiveProviderSteeringRoute(for session: AgentTabSession, attachments: [AgentFileAttachment] = []) -> W25ActiveSteeringRoute? {
        w25RequiredLinks.inputRouting(for: session, hasImages: !attachments.isEmpty).activeSteering
    }

    /// Withdraws a managed turn whose live state no longer matches the route it was classified onto.
    ///
    /// Classification and submission share one session-actor pass, so this is a drift guard rather than
    /// an expected path. It never starts a run, never queues a follow-up, and never restores a
    /// composer draft: it removes the attributed row it just appended and reports `notAccepted`.
    private func w25WithdrawManagedTurn(
        _ managedTurn: AgentNoncomposerTurn,
        userItemID: UUID,
        session: AgentTabSession,
        tabID: UUID,
        anchorRollback: AgentTurnUserAnchorRollbackState
    ) {
        AgentSessionComposerSubmitRuntime.withdrawPreparedInput(userItemID, from: session)
        scope.turnTiming.rollbackAgentTurnUserAnchor(anchorRollback, session: session)
        scope.presentation.bindingChanged(session)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        scope.persistence.scheduleSave(for: session)
        managedTurn.sink.resolve(.notAccepted(
            message: "The session changed state before the steer could be routed. Nothing was delivered."
        ))
    }

    private func w25ShouldSignalMCPDelivery(for session: AgentTabSession) -> Bool {
        guard session.mcpControlContext != nil,
              session.runState == .running,
              !session.isMCPInstructionDispatchInProgress
        else {
            return false
        }
        return w25MCPDeliveryTiming(for: session) == .afterOptimisticSubmit
    }

    private func w25MCPDeliveryTiming(
        for session: AgentTabSession
    ) -> W25MCPDeliveryTiming {
        switch w25ActiveProviderSteeringRoute(for: session) {
        case .claudeNativeInterrupt, .acpPrompt:
            .afterProviderSend
        case nil:
            session.selectedAgent == .codexExec
                ? .afterProviderSend
                : .afterOptimisticSubmit
        }
    }

    @discardableResult
    func w25SubmitPreparedUserTurn(
        tabID: UUID,
        session: AgentTabSession,
        trimmedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: W25PreparedSlashTurn? = nil,
        codexAttemptID: UUID? = nil,
        steeredRun: W25MCPActiveDispatchWakeIdentity? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        managedTurn: AgentNoncomposerTurn? = nil,
        delegationDecisionBatch: AgentDelegationDecisionBatch? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil,
        providerSwitchClaim: AgentSessionComposerSubmitClaim? = nil,
        switchStart: AgentSessionLinkStopSignal<W25TurnSubmissionResult>? = nil,
        preparedTaggedInput: String? = nil,
        consumesComposerState: Bool = true,
        rowID: UUID? = nil,
        mayStillSend: (() -> Bool)? = nil,
        onRefused: (@AgentSessionActor () -> Void)? = nil,
        scheduledProviderSwitchSubmission: ((Task<W25TurnSubmissionResult, Never>) -> Void)? = nil,
        waitingInstructionReceipt: ((AgentSessionLinkManagedSteerSink) -> Void)? = nil,
        bridge: W25PreparedTurnBridge
    ) -> W25TurnSubmissionResult {
        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: (providerSwitchClaim?.canonicalHost ?? self).effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) { return .blocked(message: reason.message) }
        let canonicalHost = providerSwitchClaim?.canonicalHost
        let canonicalLocalDispatch = (canonicalHost != nil || workspaceActivation != nil)
            && isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
        if canonicalLocalDispatch {
            guard let claim = providerSwitchClaim, canonicalHost != nil,
                  claim.scope.submissions.dispatchCommand(for: claim, on: session) != nil
            else { return .blocked(message: bridge.staleMessage) }
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard stopFence?.permitsStart(of: session) ?? true else {
            return .blocked(message: "This scheduled run was cancelled by Stop.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true, !session.isCodexComputerUseArmed {
            return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
        }
        if nativePreparedTurn?.shouldEnableCodexComputerUse == true {
            guard isLocalComposerInput, managedTurn == nil, codexAttemptID == nil else {
                return .blocked(message: "Enable Computer Use in this tab before submitting /computer-use.")
            }
        }
        bridge.codexLog("[AgentModeVM] submitUserTurn: tabID=\(tabID), selectedAgent=\(session.selectedAgent), attachments=\(attachmentsToSend.count), taggedFiles=\(taggedFilesToSend.count), workflow=\(activeWorkflow?.displayName ?? "none")")
        // Composer claims preserve the exact raw snapshot separately from provider-normalized text.
        // A managed cross-session steer has no composer draft and must never restore one: an empty
        // restoration draft keeps every rollback path from writing the overseer's words into the
        // target user's composer.
        let restorationDraftText = managedTurn == nil ? (rawDraftText ?? trimmedText) : ""

        let bubbleText: String
        if !trimmedText.isEmpty {
            // When a slash-skill is active, strip the `/skillname` prefix from the bubble
            // so the user sees only their arguments (the skill pill shows the command name).
            if let workflow = activeWorkflow, workflow.displayName.hasPrefix("/") {
                let tokens = AgentSessionProviderInputRuntime.extractSlashSkillTokens(from: trimmedText)
                if let token = tokens.first {
                    let argsText = (trimmedText as NSString)
                        .substring(with: token.argumentsRange)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    bubbleText = argsText.isEmpty ? trimmedText : argsText
                } else {
                    bubbleText = trimmedText
                }
            } else {
                bubbleText = trimmedText
            }
        } else if !attachmentsToSend.isEmpty {
            bubbleText = "Sent \(attachmentsToSend.count) attachment\(attachmentsToSend.count == 1 ? "" : "s")"
        } else {
            bubbleText = "Included \(taggedFilesToSend.count) file\(taggedFilesToSend.count == 1 ? "" : "s")"
        }
        // Prepend interview instruction to the user message if enabled (first message only).
        // A managed steer carries its own RepoPrompt-framed provider text and never consumes the
        // target user's interview preference.
        let computerUseArmedAtComposition = session.isCodexComputerUseArmed
        let unexpandedWrappedText = w25ComposeOrdinaryUserTurnText(
            managedTurn?.providerText ?? nativePreparedTurn?.providerText ?? trimmedText,
            computerUseArmed: nativePreparedTurn == nil && computerUseArmedAtComposition,
            includesInterview: managedTurn == nil && (remoteInterviewFirst ?? bridge.interviewFirst())
                && (session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant })),
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: bridge.includeCleanupGuidance
        )
        let wrappedText = providerSwitchPreparation?.rawInput ?? preparedTaggedInput ?? unexpandedWrappedText
        // Once the .sending dispatch is owned by a live run (ACP keeps the marker until the turn's
        // physical acceptance), ordinary input is steering or continuation on that same run, not a
        // new handover decision. Routing it through switch admission would refuse it — including the
        // turn's own waiting-continuation reply, which would deadlock the turn.
        // Steers would cancel the ACP prompt carrying the handover (cancel + re-send), so only a
        // waiting-continuation reply may pass through while the bound dispatch is in flight;
        // everything else keeps the busy refusal until physical acceptance clears the marker.
        let switchInFlightOnActiveRun = AgentSessionLinkExecutionRuntime.providerSwitchIsInFlightOnActiveRun(session)
        let requiresAttachmentAdmission = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            && !taggedFilesToSend.isEmpty && preparedTaggedInput == nil
        let mustCarrySwitch = session.pendingHandoff.providerSwitchDelivery != nil && providerSwitchPreparation == nil
            && !switchInFlightOnActiveRun
        // A steer belongs to the run it was sent to, so it never carries a switch: that run still works, or has ended.
        // Its caller reports a steer, not a start. A Codex caller would also wait forever for one.
        if mustCarrySwitch, let steeredRun {
            let isWorking = w25_mcpActiveDispatchWakeIdentityMatches(steeredRun, session: session, in: scope)
            return .blocked(message: isWorking ? AgentSessionLinkSendFailure.targetNotIdle.message : bridge.staleMessage)
        }
        if mustCarrySwitch || requiresAttachmentAdmission {
            let claim: AgentSessionComposerSubmitClaim
            let ownsClaim = providerSwitchClaim == nil
            if let providerSwitchClaim {
                guard providerSwitchClaim.ownsInput(to: session) else { return .blocked(message: bridge.staleMessage) }
                claim = providerSwitchClaim
            } else {
                guard let target = bridge.makeTarget(tabID, session) else { return .blocked(message: bridge.staleMessage) }
                let attempt = AgentComposerSubmitAttempt(id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rawDraftText ?? trimmedText)
                guard case let .claimed(acquired) = bridge.claim(attempt) else { return .blocked(message: bridge.staleMessage) }
                claim = acquired
            }
            let capturedHandoff = session.pendingHandoff
            let capturedBinding = session.currentRestorationBindingToken
            let capturedWorkspaceID = bridge.workspaceID()
            let canonicalCommand: AgentSessionRuntimeStore.Command?
            let originatingInput: AgentSessionProviderInputRuntime
            let originatingLinks: AgentSessionLinkExecutionRuntime
            if let canonicalHost {
                guard let command = canonicalHost.scope.submissions.dispatchCommand(for: claim, on: session),
                      let input = canonicalHost.scope.installedProviderInput, let links = canonicalHost.scope.linkExecution
                else { return .blocked(message: bridge.staleMessage) }
                canonicalCommand = command
                originatingInput = input
                originatingLinks = links
            } else {
                canonicalCommand = nil
                originatingInput = scope.installedProviderInput ?? bridge.providerInput()
                originatingLinks = w25RequiredLinks
            }
            let capturedAgent = session.selectedAgent
            let capturedModel = session.selectedModelRaw
            let capturedStop = stopFence ?? AgentSessionComposerSubmitRuntime.captureStartFence(for: session, cancellation: claim.cancellation)
            let task = Task<W25TurnSubmissionResult, Never> { @AgentSessionActor [self] in
                defer { if ownsClaim { _ = claim.scope.submissions.release(claim) } }
                #if DEBUG
                    await bridge.beforeAdmission?(session)
                #endif
                guard session.isCodexComputerUseArmed == computerUseArmedAtComposition else {
                    return .blocked(message: bridge.staleMessage)
                }
                var expectedHandoff = capturedHandoff
                @AgentSessionActor
                func inputIsCurrent() -> Bool {
                    let workspaceIsCurrent = if let canonicalHost {
                        canonicalCommand?.isCurrent == true && canonicalHost.workspaceActivation?.isCurrent == true
                    } else {
                        true // The presenter fence is checked at the async boundaries below.
                    }
                    return scope.sessions[tabID] === session && claim.ownsInput(to: session)
                        && claim.keepsModelSelection(of: session) && capturedStop.permitsStart(of: session)
                        && workspaceIsCurrent && !Task.isCancelled
                        && session.currentRestorationBindingToken == capturedBinding
                        && session.pendingHandoff == expectedHandoff
                        && session.selectedAgent == capturedAgent && session.selectedModelRaw == capturedModel
                        && session.isCodexComputerUseArmed == computerUseArmedAtComposition
                }
                func presenterInputIsCurrent() async -> Bool {
                    if canonicalHost != nil { return true }
                    guard await bridge.presenterIsCurrent() else { return false }
                    return await bridge.liveWorkspaceID() == capturedWorkspaceID
                }
                guard await presenterInputIsCurrent(), inputIsCurrent() else { return .blocked(message: bridge.staleMessage) }
                var preparedInput = preparedTaggedInput
                if requiresAttachmentAdmission {
                    let result: AgentSessionProviderInputRuntime.TaggedFileAugmentation
                    do {
                        result = try await originatingInput.prepareUserInput(
                            wrappedText, taggedFileAttachments: taggedFilesToSend, agent: capturedAgent,
                            workspacePaths: canonicalHost == nil ? bridge.workspacePaths() : [],
                            workspace: {
                                if let canonicalHost {
                                    return try await canonicalHost.captureCanonicalInput(session: session, command: canonicalCommand).workspace
                                }
                                return await bridge.workspaceSource(tabID, session)
                            },
                            workspaceCaptureOrder: canonicalHost == nil ? .afterSkillExpansion : .beforeSkillExpansion,
                            skipsSlashExpansion: false, isCurrent: inputIsCurrent
                        )
                    } catch {
                        return .blocked(message: "The originating workspace changed while reading the attachments.")
                    }
                    guard await presenterInputIsCurrent(), inputIsCurrent() else { return .blocked(message: bridge.staleMessage) }
                    if let failure = result.failureMessage {
                        let message = failure + "\nRemove the attachment(s) or retry before sending."
                        if ownsClaim, scheduledProviderSwitchSubmission == nil {
                            let submittedDraft = claim.attempt.rawDraftSnapshot
                            let restored = w25RestoreRejectedManualSubmissionComposerState(
                                tabID: tabID, session: session,
                                draftText: scope.drafts.text(for: tabID) == submittedDraft ? "" : submittedDraft,
                                attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                                workflow: restorationSelectedWorkflow,
                                workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                                message: message, originalScope: nil
                            ) { _ in }
                            if restored { await bridge.publishWorkflowAsync(tabID, session.selectedWorkflow) }
                        }
                        return .blocked(message: message)
                    }
                    preparedInput = result.text
                    #if DEBUG
                        await bridge.afterTaggedPreparation?(session)
                    #endif
                    guard await presenterInputIsCurrent(), inputIsCurrent() else { return .blocked(message: bridge.staleMessage) }
                }
                var renewalFailure: AgentSessionLinkSendFailure?
                if !switchInFlightOnActiveRun, delegationDecisionBatch == nil {
                    renewalFailure = await claim.scope.handoff.renewUnconfirmedProviderSwitch(for: session, isCurrent: inputIsCurrent)
                    expectedHandoff = session.pendingHandoff
                }
                let admission: Result<AgentProviderSwitchSendPreparation?, AgentSessionLinkSendFailure> = if let renewalFailure {
                    .failure(renewalFailure)
                } else if switchInFlightOnActiveRun || capturedHandoff.providerSwitchDelivery == nil {
                    .success(nil)
                } else {
                    await originatingLinks.providerSwitchSendAdmission(
                        session: session, input: preparedInput ?? wrappedText, attachments: attachmentsToSend,
                        taggedFiles: preparedInput == nil ? taggedFilesToSend : [],
                        skipsSlashExpansion: preparedInput != nil,
                        renewed: delegationDecisionBatch == nil,
                        isCurrent: inputIsCurrent
                    )
                }
                guard await presenterInputIsCurrent(), inputIsCurrent() else { return .blocked(message: bridge.staleMessage) }
                switch admission {
                case let .failure(failure):
                    let message = failure.message
                    // A managed steer has no caller awaiting this task; resolve its sink now or
                    // the overseer would wait out the outcome timeout for a turn never sent.
                    managedTurn?.sink.resolve(.notAccepted(message: message))
                    return .blocked(message: message)
                case let .success(preparation):
                    guard capturedHandoff.providerSwitchDelivery == nil || switchInFlightOnActiveRun || preparation != nil
                    else { return .blocked(message: bridge.staleMessage) }
                    // An agent is told whether its message started. The claim is held until then, so no other
                    // message can take this one for an abandoned attempt before its handover is saved.
                    let switchStart: AgentSessionLinkStopSignal<W25TurnSubmissionResult>? =
                        preparation == nil || isLocalComposerInput ? nil : .init()
                    let result = w25SubmitPreparedUserTurn(
                        tabID: tabID, session: session, trimmedText: trimmedText,
                        attachmentsToSend: attachmentsToSend, taggedFilesToSend: taggedFilesToSend,
                        activeWorkflow: activeWorkflow, nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID, rawDraftText: rawDraftText, composerOrigin: composerOrigin,
                        restorationSelectedWorkflow: restorationSelectedWorkflow,
                        restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                        managedTurn: managedTurn, stopFence: capturedStop, isLocalComposerInput: isLocalComposerInput,
                        remoteInterviewFirst: remoteInterviewFirst,
                        providerSwitchPreparation: preparation, providerSwitchClaim: claim, switchStart: switchStart,
                        preparedTaggedInput: preparedInput, consumesComposerState: consumesComposerState,
                        rowID: rowID, mayStillSend: mayStillSend, onRefused: onRefused, bridge: bridge
                    )
                    if result == .submitted, ownsClaim, isLocalComposerInput { claim.scope.submissions.clearSubmittedDraft(claim) }
                    guard result == .submitted, let switchStart else { return result }
                    let start = await switchStart.value()
                    if start == .submitted { return start }
                    // An earlier save may hold the refused row, and a retry would then reach the provider beside it.
                    let removed = await claim.scope.retainMessageEffect(for: session) {
                        guard let writer = claim.command?.writer, writer.isCurrent,
                              case .success = await claim.scope.persistence.flushSaveRequired(writer: writer)
                        else { return false }
                        return writer.isCurrent
                    }.value
                    if removed { return start }
                    if claim.command?.writer.isCurrent == true, session.isDirty { claim.scope.persistence.scheduleSave(for: session) }
                    return .blocked(message: AgentSessionLinkSendFailure.persistenceIndeterminate.message)
                }
            }
            scheduledProviderSwitchSubmission?(task)
            return .submitted // Existing sync ingress means scheduled; claimed/MCP callers await it.
        }
        // Nothing suspends between here and choosing the route.
        guard mayStillSend?() ?? true else { return .blocked(message: bridge.staleMessage) }
        if AgentSessionAttachmentRuntime.refusesFiles(attachmentsToSend, for: session, links: canonicalHost?.scope.linkExecution ?? w25RequiredLinks) {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }
        if !canonicalLocalDispatch, !taggedFilesToSend.isEmpty,
           (canonicalHost?.scope.linkExecution ?? w25RequiredLinks).inputRouting(for: session, hasImages: !attachmentsToSend.isEmpty).composer == .followUp
        {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }
        // Original attachments remain on the row and in every recovery snapshot. Only the
        // provider-facing list is consumed: prepared bytes must not be read a second time.
        let providerTaggedFiles = preparedTaggedInput == nil ? taggedFilesToSend : []
        let providerSkipsSlashExpansion = preparedTaggedInput != nil
        if !canonicalLocalDispatch, let providerSwitchPreparation {
            guard w25RequiredLinks.providerSwitchPreparationIsCurrent(providerSwitchPreparation, session: session)
            else {
                return .blocked(message: AgentSessionLinkSendFailure.providerHandoverNeedsReview.message)
            }
        }
        if consumesComposerState, !canonicalLocalDispatch, providerSwitchPreparation != nil || preparedTaggedInput != nil {
            if isLocalComposerInput {
                let clearWorkflow = session.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration
                AgentSessionComposerSubmitRuntime.consumeStagedComposerInput(
                    for: session, attachments: attachmentsToSend, tags: taggedFilesToSend, clearWorkflow: clearWorkflow
                )
                if clearWorkflow { bridge.publishWorkflow(tabID, nil) }
            }
        }
        if managedTurn == nil, remoteInterviewFirst == nil, bridge.interviewFirst(), nativePreparedTurn == nil,
           isLocalComposerInput || providerSwitchPreparation != nil,
           session.items.isEmpty || !session.items.contains(where: { $0.kind == .assistant }) { bridge.clearInterviewFirst() }
        let codexCompactionInFlight = session.selectedAgent == .codexExec
            && codexCoordinator.isCodexCompactionInFlight(session: session)

        // Mentions in an overseer's words must not change the target user's file selection.
        if managedTurn == nil, canonicalHost == nil || canonicalHost === self {
            bridge.autoSelect(tabID, trimmedText, taggedFilesToSend)
        }

        var userItem = AgentChatItem.user(
            bubbleText,
            id: rowID ?? providerSwitchClaim?.attempt.id ?? UUID(),
            attachments: attachmentsToSend,
            taggedFileAttachments: taggedFilesToSend,
            sequenceIndex: session.nextSequenceIndex,
            workflow: activeWorkflow,
            crossSessionAttribution: managedTurn?.attribution,
            externalInputMetadata: managedTurn?.externalInputMetadata,
            dispatchedProviderText: managedTurn != nil ? unexpandedWrappedText : nil
        )
        userItem.delegationDecisionBatch = delegationDecisionBatch
        let registersLocalComposerOrigin = composerOrigin == .localComposer && isLocalComposerInput
            && managedTurn == nil && codexAttemptID == nil && !trimmedText.isEmpty
        let steeringMessage: String? = if let managedTurn, managedTurn.externalInputMetadata != nil {
            managedTurn.providerText
        } else {
            trimmedText.isEmpty ? nil : trimmedText
        }
        if canonicalLocalDispatch, let originalHost = canonicalHost, let claim = providerSwitchClaim {
            let afterRestartStop: (@Sendable () async -> Void)?
            let attachmentRestartFinished: (() -> Void)?
            #if DEBUG
                afterRestartStop = bridge.afterAttachmentRestartStop
                attachmentRestartFinished = bridge.attachmentRestartFinished.map { finished in { Task { await finished() } } }
            #else
                afterRestartStop = nil
                attachmentRestartFinished = nil
            #endif
            let result = originalHost.scope.submissions.acceptCanonicalInput(
                .init(
                    row: userItem, message: wrappedText, providerTaggedFiles: providerTaggedFiles,
                    restorationDraftText: restorationDraftText,
                    followUpDraftText: userItem.returnedText(typed: restorationDraftText),
                    steeringDraftText: trimmedText,
                    workflow: restorationSelectedWorkflow, workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    steeringMessage: steeringMessage, skipsSlashExpansion: providerSkipsSlashExpansion,
                    registersLocalComposerOrigin: registersLocalComposerOrigin,
                    consumesPreparedAttachments: consumesComposerState,
                    stopFence: stopFence, providerSwitchPreparation: providerSwitchPreparation
                ),
                claim: claim, host: originalHost, onRefused: onRefused,
                rejectedPresentation: { [weak self] _ in
                    guard let self, scope.sessions[tabID] === session else { return }
                    let workflow = session.selectedWorkflow
                    Task { await bridge.publishWorkflowAsync(tabID, workflow) }
                },
                afterAttachmentRestartStop: afterRestartStop, attachmentRestartFinished: attachmentRestartFinished
            )
            let admission: W25TurnSubmissionResult = switch result {
            case .queued: .submitted
            case let .refused(message): .blocked(message: message)
            }
            bridge.recordResult(admission, claim)
            return admission
        }

        let originalScope = scope
        let originalHost = self
        let originalMembership = originalScope.membership(of: session)
        let originalBindingGeneration = session.bindingTransitionGeneration
        func preparedTurnIsCurrent() -> Bool {
            scope.sessions[tabID] === session && originalMembership?.isCurrent == true
                && session.bindingTransitionGeneration == originalBindingGeneration
        }
        if session.runState.isActive, session.runState != .waitingForUser {
            scope.stream.flushPendingAssistantDelta(session)
        }
        w25RequiredLinks.agentSelfCompactCancelForAcceptedLocalInput(session)
        AgentSessionComposerSubmitRuntime.notePreparedInputAccepted(for: session)
        userItem.sequenceIndex = session.nextSequenceIndex
        let acceptedSwitchPreparation = providerSwitchPreparation?.accepting(userItem.id, session: session)
        let turnRuntimeAnchorRollback = scope.turnTiming.recordAgentTurnUserAnchor(for: session, userItem: userItem)
        let localComposerCandidate = AgentSessionComposerSubmitRuntime.publishPreparedInput(
            userItem, on: session, typedText: restorationDraftText,
            recordsOptimisticInput: isLocalComposerInput && managedTurn == nil && codexAttemptID == nil,
            registersLocalOrigin: registersLocalComposerOrigin
        )
        if managedTurn == nil, isLocalComposerInput,
           let endpoint = w25RequiredLinks.agentSessionLinkObserverEndpoint(tabID: tabID)
        {
            AgentSessionComposerSubmitRuntime.releaseObserverWaits(for: session, endpoint: endpoint)
        }
        managedTurn?.sink.noteAppended(itemID: userItem.id)
        AgentSessionComposerSubmitRuntime.recordPreparedInputAudit(userItem, for: session)
        // This is the single acceptance point for every local user turn, including waiting-instruction
        // continuations, and deliberately so: it is where the local user takes the submission gate.
        // A wake that has not yet reached its own dispatch boundary loses here and is released with
        // no provider call and no row — its queued content simply rides this turn instead. A wake
        // that already owns the gate is left alone: its physical call may be in flight, so the user's
        // turn queues behind it as the next accepted successor rather than racing it.
        if let observerEndpoint = w25RequiredLinks.agentSessionLinkObserverEndpoint(tabID: tabID) {
            w25RequiredLinks.cancelAgentSessionLinkAutoWake(for: observerEndpoint, reason: .localUserWon)
        }
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session)

        func withdrawRow() {
            AgentSessionComposerSubmitRuntime.withdrawPreparedInput(userItem.id, from: session)
            guard preparedTurnIsCurrent() else { return }
            originalScope.turnTiming.rollbackAgentTurnUserAnchor(turnRuntimeAnchorRollback, session: session)
            originalScope.presentation.requestUIRefresh(for: session, urgent: true)
            if preparedTurnIsCurrent() { originalScope.persistence.scheduleSave(for: session) }
        }

        var switchRunBegan = false
        let switchOutcome = switchStart.map { start in
            AgentRunStartOutcomeRecorder(attemptStarted: { _ in
                switchRunBegan = true
                start.finish(.submitted)
            })
        }
        // The sender hears of a refusal, so the message never goes to the composer of the person using this chat.
        switchOutcome?.refusedInputOwner = .caller
        /// Before a run begins the provider has nothing, so a refused message leaves the chat and its sender is told.
        func settleSwitchStart() {
            guard let switchStart, let switchOutcome else { return }
            guard !switchRunBegan, case let .startFailed(message) = switchOutcome.outcome else {
                return switchStart.finish(.submitted)
            }
            if preparedTurnIsCurrent(), session.items.contains(where: { $0.id == userItem.id }) {
                if session.pendingHandoff.providerSwitchDispatch?.acceptedInputID == userItem.id { session.pendingHandoff.returnUnsent() }
                withdrawRow()
            }
            switchStart.finish(.blocked(message: message ?? bridge.staleMessage))
        }

        func recoverRejectedPreparedTurn(draftText: String, message: String) {
            settleSwitchStart()
            // An agent waiting for this start was told it began, so the chat says what went wrong.
            if switchStart != nil {
                let isShown = session.items.last.map { $0.kind == .error && $0.text == message } == true
                guard switchRunBegan, preparedTurnIsCurrent(), stopFence?.permitsStart(of: session) != false, !isShown else { return }
                session.appendItem(.error(message, sequenceIndex: session.nextSequenceIndex))
                originalScope.presentation.requestUIRefresh(for: session, urgent: true)
                originalScope.persistence.scheduleSave(for: session)
                return
            }
            guard preparedTurnIsCurrent(), session.composerStartCancellation?.isWithdrawn != true,
                  w25RestoreRejectedManualSubmissionComposerState(
                      tabID: tabID, session: session,
                      draftText: draftText, attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                      workflow: restorationSelectedWorkflow,
                      workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                      message: message, originalScope: originalScope,
                      publishWorkflow: { workflow in Task { await bridge.publishWorkflowAsync(tabID, workflow) } }
                  ),
                  preparedTurnIsCurrent()
            else { return }
            withdrawRow()
        }

        if session.runState == .running,
           !session.isMCPInstructionDispatchInProgress
        {
            bridge.steeringLog("[AgentRunSteeringWake] manual active submit accepted tab=\(tabID) runState=\(session.runState.rawValue) agent=\(session.selectedAgent.displayName) runID=\(String(describing: session.runID)) hasMCPContext=\(session.mcpControlContext != nil)")
            if let steeringOriginIdentity = session.runID.map({ (runID: $0, attemptID: session.activeRunAttemptID) }),
               session.selectedAgent != .codexExec || codexCompactionInFlight
            {
                Task { [weak session] in
                    guard let session, await bridge.hasMCPServer() else { return }
                    await originalHost.route.toolExecutionRuntime.wakeAgentRunWaitersOwnedByActiveRun(
                        runID: steeringOriginIdentity.runID,
                        source: "manual-active-submit-parent-run",
                        steeringMessage: steeringMessage,
                        steeringOriginRunID: { [weak session] in
                            guard let session else { return nil }
                            guard originalScope.sessions[tabID] === session, session.runState.isActive,
                                  session.runID == steeringOriginIdentity.runID,
                                  session.activeRunAttemptID == steeringOriginIdentity.attemptID else { return nil }
                            return steeringOriginIdentity.runID
                        },
                        publicationForSessionID: { [publication = originalScope.mcp] childSessionID in
                            publication.waitPublication(sessionID: childSessionID)
                        }
                    )
                }
            }
            if session.mcpControlContext != nil {
                bridge.wakeControlledWaiters(session, steeringMessage, originalScope)
            }
        }

        if w25ShouldSignalMCPDelivery(for: session) {
            originalScope.mcp.signalMCPInstructionDeliveredFireAndForget(for: session)
        }

        func dispatchWaitingInstruction() {
            let originalLinks = w25RequiredLinks
            // A caller holding the receipt hears about a refusal, so nothing returns to the user's draft.
            let receipt = waitingInstructionReceipt == nil ? nil : AgentSessionLinkManagedSteerSink()
            if let receipt { waitingInstructionReceipt?(receipt) }
            originalLinks.dispatchLocalWaitingInstruction(
                session: session, text: wrappedText, row: userItem, providerTaggedFiles: providerTaggedFiles ?? taggedFilesToSend,
                rollback: turnRuntimeAnchorRollback, draftText: restorationDraftText,
                workflow: restorationSelectedWorkflow, workflowGeneration: restorationSelectedWorkflowMutationGeneration, localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion, sink: managedTurn?.sink ?? receipt,
                rejectedPresentation: { [weak self] _ in
                    guard let self, w25RequiredLinks === originalLinks else { return }
                    let workflow = session.selectedWorkflow
                    Task { await bridge.publishWorkflowAsync(tabID, workflow) }
                }
            )
        }

        let route = w25RequiredLinks.inputRouting(for: session, hasImages: !attachmentsToSend.isEmpty).composer
        let localClaim = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil ? providerSwitchClaim : nil
        switch route {
        case .steer: break // The steering queue can still refuse the transfer below.
        default: bridge.recordResult(.submitted, localClaim)
        }
        // A managed turn never starts a run, so it is withdrawn below on the start route.
        if route != .codex, route != .start || managedTurn != nil { switchStart?.finish(.submitted) }
        if route == .waitingInstruction, session.selectedAgent == .codexExec {
            dispatchWaitingInstruction()
            return .submitted
        }

        if route == .codex {
            let dispatchTicket = AgentSessionComposerSubmitRuntime.issueCodexDispatchTicket(for: session)
            let producerStopFence = stopFence ?? AgentSessionComposerSubmitRuntime.captureStartFence(for: session, cancellation: session.composerStartCancellation)
            func removeOptimisticCodexRow(reason: String) {
                guard preparedTurnIsCurrent() else { return }
                w25RemoveUnconfirmedOptimisticCodexUserItem(
                    session: session, itemID: userItem.id, reason: reason, originalScope: originalScope, log: bridge.steeringLog
                )
            }
            let fallbackContext = AgentTabSession.CodexFallbackSubmissionContext(
                queueID: UUID(),
                providerText: wrappedText,
                attachments: attachmentsToSend,
                taggedFileAttachments: taggedFilesToSend,
                draftText: restorationDraftText,
                optimisticUserItemID: userItem.id,
                origin: codexAttemptID.map(AgentTabSession.CodexFallbackOrigin.mcp) ?? .manual,
                dispatchTicket: dispatchTicket,
                stopFence: producerStopFence,
                isLocalUserInput: isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
            )
            // The exact run a managed steer was classified to steer. If it settles before dispatch,
            // the steer is withdrawn rather than becoming a new turn outside the durable idle path.
            let managedSteerRunID = session.runID
            let managedSteerAttemptID = session.activeRunAttemptID
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                defer { settleSwitchStart() }
                // This producer owns every rollback decision. Close only after those decisions,
                // including serial-gate cancellation that deliberately retains the row.
                defer { AgentSessionComposerSubmitRuntime.retainLocalComposerOrigin(localComposerCandidate, for: session) }
                var handedOffToSerialDispatch = false
                defer {
                    if !handedOffToSerialDispatch {
                        AgentSessionComposerSubmitRuntime.cancelCodexDispatchTicket(dispatchTicket, for: session)
                    }
                }
                // Resolve the original receipt even when dispatch exits before it reaches the provider.
                var sendOutcome: CodexAgentModeCoordinator.NativeSendOutcome? = nil
                defer {
                    if let codexAttemptID {
                        let terminalState: CodexSteerAckTracker.TerminalState = if Task.isCancelled || composerStart?.isWithdrawn == true {
                            .cancelled
                        } else if let sendOutcome {
                            switch sendOutcome {
                            case .sent: .steerAccepted
                            case let .queuedFallback(queueID, _): .durablyQueued(queueID: queueID)
                            case let .preDispatchRejected(message), let .failed(message): .failed(message: message)
                            case let .stale(reason): .stale(reason: reason)
                            case .cancelled: .cancelled
                            }
                        } else if !preparedTurnIsCurrent() {
                            .stale(reason: "The tab session changed during Codex dispatch.")
                        } else {
                            .stale(reason: "Codex steer could not be delivered because dispatch did not complete.")
                        }
                        AgentSessionComposerSubmitRuntime.resolveCodexInput(codexAttemptID, state: terminalState, for: session)
                    }
                }
                if let codexAttemptID {
                    guard await AgentSessionComposerSubmitRuntime.awaitCodexInputAuthorization(codexAttemptID, for: session) else {
                        removeOptimisticCodexRow(reason: "dispatch authorization did not complete")
                        return
                    }
                }
                guard !Task.isCancelled, preparedTurnIsCurrent(), composerStart?.isWithdrawn != true else { return }
                handedOffToSerialDispatch = true
                guard await AgentSessionComposerSubmitRuntime.awaitCodexDispatchTurn(dispatchTicket, for: session) else {
                    return
                }
                defer {
                    AgentSessionComposerSubmitRuntime.finishCodexDispatchTicket(dispatchTicket, for: session)
                }
                // A managed steer additionally re-proves its exact endpoint and the exact active run
                // at dispatch: this task runs after the serial gate, an in-place rebind in between
                // must not receive direction the grant never covered, and a run that settled in
                // between must not be restarted from here. Either refusal withdraws the row below.
                let endpointMatches: Bool = if let turn = managedTurn {
                    if originalHost.workspaceActivation != nil {
                        originalScope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) == turn.endpoint
                    } else {
                        await bridge.legacyEndpoint(tabID, turn.endpoint.sessionID) == W25EndpointIdentity(turn.endpoint)
                    }
                } else {
                    true
                }
                let dispatchIsCurrent = !Task.isCancelled && preparedTurnIsCurrent() && composerStart?.isWithdrawn != true
                    && producerStopFence.permitsStart(of: session) && endpointMatches
                    && (managedTurn == nil || (
                        session.runState.isActive
                            && session.runID == managedSteerRunID && session.activeRunAttemptID == managedSteerAttemptID
                    ))
                sendOutcome = if dispatchIsCurrent {
                    if let activation = originalHost.workspaceActivation {
                        if let command = try? originalScope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID) {
                            await originalHost.startCanonicalRequest(
                                command: command,
                                message: wrappedText,
                                attachments: attachmentsToSend,
                                taggedFileAttachments: providerTaggedFiles,
                                codexFallbackContext: fallbackContext,
                                options: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence),
                                outcome: switchOutcome,
                                providerSwitchPreparation: acceptedSwitchPreparation
                            )
                        } else {
                            .preDispatchRejected(message: bridge.staleMessage)
                        }
                    } else if await bridge.presenterIsCurrent(), preparedTurnIsCurrent() {
                        await bridge.start(
                            tabID,
                            wrappedText,
                            attachmentsToSend,
                            providerTaggedFiles,
                            fallbackContext,
                            activeWorkflow,
                            AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence),
                            switchOutcome,
                            acceptedSwitchPreparation
                        )
                    } else {
                        .preDispatchRejected(message: bridge.staleMessage)
                    }
                } else {
                    .preDispatchRejected(
                        message: "Codex did not send because the tab session changed before provider dispatch."
                    )
                }
                // Rollback and timer changes require the original turn; the receipt above does not.
                guard !Task.isCancelled, preparedTurnIsCurrent(), composerStart?.isWithdrawn != true else { return }
                let rejectedManualSubmissionMessage: String? = switch sendOutcome {
                case let .preDispatchRejected(message)?:
                    message
                case .cancelled?:
                    "Codex send was cancelled before provider dispatch."
                default:
                    nil
                }
                // A failed or stale send can have reached Codex, so its row stays.
                if codexAttemptID != nil, sendOutcome == nil || rejectedManualSubmissionMessage != nil {
                    removeOptimisticCodexRow(reason: "send outcome was not accepted or durably queued")
                }
                if let rejectedManualSubmissionMessage,
                   codexAttemptID == nil
                {
                    // The dispatch ticket remains held through this synchronous
                    // rollback/restore, so the next queued send cannot observe
                    // partially restored state.
                    recoverRejectedPreparedTurn(
                        draftText: composerStart?.didRestoreDraft == true ? "" : fallbackContext.draftText,
                        message: rejectedManualSubmissionMessage
                    )
                } else {
                    // Any retained or durably accepted optimistic submission is
                    // the new timer baseline for later rollback.
                    AgentSessionComposerSubmitRuntime.retainCodexRunTimer(for: session)
                }
            }
            return W25TurnSubmissionResult.submitted
        }

        if route == .restartClaudeForImages {
            let producerStopFence = stopFence ?? AgentSessionComposerSubmitRuntime.captureStartFence(for: session, cancellation: session.composerStartCancellation)
            Task { @AgentSessionActor [weak self, weak session] in
                guard let self, let session else { return }
                defer { AgentSessionComposerSubmitRuntime.retainLocalComposerOrigin(localComposerCandidate, for: session) }
                #if DEBUG
                    defer { if let finished = bridge.attachmentRestartFinished { Task { await finished() } } }
                #endif
                @AgentSessionActor
                func restoreIfStopped() {
                    recoverRejectedPreparedTurn(
                        draftText: restorationDraftText,
                        message: "This scheduled run was cancelled before dispatch."
                    )
                }
                guard await bridge.presenterIsCurrent(), preparedTurnIsCurrent(), producerStopFence.permitsStart(of: session)
                else {
                    restoreIfStopped()
                    return
                }
                await bridge.cancelForRestart(tabID)
                #if DEBUG
                    await bridge.afterAttachmentRestartStop?()
                #endif
                // This submission itself issued one Stop; any additional Stop invalidates it.
                guard await bridge.presenterIsCurrent(), !Task.isCancelled, preparedTurnIsCurrent(),
                      session.composerStartCancellation?.isWithdrawn != true,
                      session.persistentSessionBindingIdentity == producerStopFence.binding,
                      session.stopState.cancellationCount == producerStopFence.cancellationCount + 1
                else {
                    restoreIfStopped()
                    return
                }
                let resumedFence = AgentRunStartStopFence(session: session)
                _ = await bridge.start(
                    tabID,
                    wrappedText,
                    attachmentsToSend,
                    providerTaggedFiles,
                    nil,
                    activeWorkflow,
                    AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: resumedFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    nil,
                    acceptedSwitchPreparation
                )
            }
            return W25TurnSubmissionResult.submitted
        }
        if route == .waitingInstruction {
            dispatchWaitingInstruction()
            return .submitted
        }

        // Managed steering must remain tied to its original live provider path.
        if let managedTurn, route != .steer(.claudeNativeInterrupt), route != .steer(.acpPrompt) {
            w25WithdrawManagedTurn(
                managedTurn,
                userItemID: userItem.id,
                session: session,
                tabID: tabID,
                anchorRollback: turnRuntimeAnchorRollback
            )
            return .submitted
        }

        if route == .start {
            let producerStopFence = stopFence ?? AgentSessionComposerSubmitRuntime.captureStartFence(for: session, cancellation: session.composerStartCancellation)
            let composerStart = isLocalComposerInput && managedTurn == nil && codexAttemptID == nil
                ? session.composerStartCancellation : nil
            composerStart?.retainProducer()
            Task {
                defer { composerStart?.releaseProducer() }
                defer { settleSwitchStart() }
                let draftText = composerStart?.didRestoreDraft == true ? "" : restorationDraftText
                if let activation = originalHost.workspaceActivation {
                    guard preparedTurnIsCurrent(),
                          let command = try? originalScope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)
                    else {
                        recoverRejectedPreparedTurn(draftText: draftText, message: bridge.staleMessage)
                        return
                    }
                    let outcome = await originalHost.startCanonicalRequest(
                        command: command,
                        message: wrappedText,
                        attachments: attachmentsToSend,
                        taggedFileAttachments: providerTaggedFiles,
                        codexFallbackContext: nil,
                        options: AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                        outcome: switchOutcome,
                        providerSwitchPreparation: acceptedSwitchPreparation
                    )
                    if case let .preDispatchRejected(message)? = outcome {
                        recoverRejectedPreparedTurn(
                            draftText: composerStart?.didRestoreDraft == true ? "" : restorationDraftText,
                            message: message
                        )
                    }
                    return
                }
                guard await bridge.presenterIsCurrent(), preparedTurnIsCurrent() else {
                    recoverRejectedPreparedTurn(draftText: draftText, message: bridge.staleMessage)
                    return
                }
                let outcome = await bridge.start(
                    tabID,
                    wrappedText,
                    attachmentsToSend,
                    providerTaggedFiles,
                    nil,
                    activeWorkflow,
                    AgentDirectRunStartOptions(skipsSlashExpansion: providerSkipsSlashExpansion, stopFence: producerStopFence, localComposerCandidate: localComposerCandidate, initialUserItemID: userItem.id, restorationDraftText: restorationDraftText),
                    switchOutcome,
                    acceptedSwitchPreparation
                )
                if case let .preDispatchRejected(message)? = outcome, isLocalComposerInput, !attachmentsToSend.isEmpty, composerStart?.isWithdrawn != true {
                    recoverRejectedPreparedTurn(draftText: composerStart?.didRestoreDraft == true ? "" : restorationDraftText, message: message)
                }
            }
        } else if case let .steer(steering) = route {
            #if DEBUG
                bridge.initializeLegacyRunService()
            #endif
            let accepted = w25RequiredLinks.submitActiveProviderSteering(
                steering,
                session: session,
                wrappedText: wrappedText,
                attachmentsToSend: attachmentsToSend,
                taggedFilesToSend: taggedFilesToSend,
                trimmedText: trimmedText,
                userItem: userItem,
                managedTurn: managedTurn,
                localComposerCandidate: localComposerCandidate,
                skipsSlashExpansion: providerSkipsSlashExpansion,
                providerTaggedFiles: providerTaggedFiles
            )
            if accepted {
                bridge.recordResult(.submitted, localClaim)
                scope.usage.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            } else {
                AgentSessionComposerSubmitRuntime.retainLocalComposerOrigin(localComposerCandidate, for: session)
                if let managedTurn {
                    w25WithdrawManagedTurn(
                        managedTurn, userItemID: userItem.id, session: session, tabID: tabID,
                        anchorRollback: turnRuntimeAnchorRollback
                    )
                }
            }
        } else {
            scope.usage.enqueueUserTurnEstimate(message: wrappedText, attachments: attachmentsToSend, for: session)
            // Shared follow-up queue for providers that consume queued instructions at the next turn boundary.
            let followUpStopFence = stopFence
                ?? AgentSessionComposerSubmitRuntime.captureStartFence(for: session, cancellation: session.composerStartCancellation)
            var followUp = AgentRunPendingInstruction(
                providerText: wrappedText,
                localDraftText: managedTurn == nil ? userItem.returnedText(typed: restorationDraftText) : nil,
                stopFence: followUpStopFence,
                skipsSlashExpansion: providerSkipsSlashExpansion
            )
            followUp.rowID = userItem.id
            // Accepted retained follow-up ownership: later Stop/provider failure restores drafts, not this row.
            AgentSessionComposerSubmitRuntime.queuePreparedFollowUp(followUp, candidate: localComposerCandidate, for: session)
        }
        return W25TurnSubmissionResult.submitted
    }

    struct W25StopFence {
        private let tabID: UUID?
        private let sessionID: UUID?
        private let workspaceID: UUID?
        private let bindingGeneration: UUID?
        private let cancellationGeneration: UUID
        private let cancellationCount: UInt64
        private let explicitStopGeneration: UUID

        init(_ fence: AgentRunStartStopFence) {
            tabID = fence.binding?.tabID
            sessionID = fence.binding?.sessionID
            workspaceID = fence.binding?.workspaceID
            bindingGeneration = fence.binding?.generation
            cancellationGeneration = fence.cancellationGeneration
            cancellationCount = fence.cancellationCount
            explicitStopGeneration = fence.explicitStopGeneration
        }

        var stopFence: AgentRunStartStopFence {
            let binding: AgentPersistentSessionBindingIdentity? = if let tabID, let sessionID, let bindingGeneration {
                .init(tabID: tabID, sessionID: sessionID, generation: bindingGeneration, workspaceID: workspaceID)
            } else { nil }
            return .init(
                binding: binding, cancellationGeneration: cancellationGeneration,
                cancellationCount: cancellationCount, explicitStopGeneration: explicitStopGeneration
            )
        }
    }

    func w25SubmitDelegationDecision(
        _ batch: AgentDelegationDecisionBatch, tabID: UUID, expectedSessionID: UUID, fence: W25StopFence,
        persistedItemID: UUID?, acceptedAt: Date?, isTerminating: Bool, bridge: W25PreparedTurnBridge, windowIsOpen: @escaping @Sendable () async -> Bool
    ) async -> DelegationDecisionDeliveryOutcome {
        let stopFence = fence.stopFence
        let text = batch.text
        let deletion = AgentSessionDeletionRegistry.shared
        guard !isTerminating,
              !deletion.isPermanentlyDeleted(sessionID: expectedSessionID),
              !deletion.isDeletionInProgress(sessionID: expectedSessionID) else { return .retry }
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == expectedSessionID,
              stopFence.permitsQueuedDelivery(to: session),
              let endpoint = w25RequiredLinks.agentSessionLinkObserverEndpoint(tabID: tabID) else { return .retry }
        var readiness = AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
            session: session, endpointMatchesGrant: true, isClosing: false
        )
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            readiness.runStateIsActive = false
            readiness.hasWaitingPrompt = false
        }
        guard AgentSessionLinkDeliveryReadiness.evaluate(snapshot: readiness).isReady else { return .retry }
        if persistedItemID != nil, session.runState.isActive {
            return .retry
        }
        if let persistedItemID, !session.items.contains(where: { $0.id == persistedItemID && $0.kind == .user && $0.text == text }) {
            return .indeterminate // Never recreate an accepted row whose identity can no longer be proved.
        }
        // An app-authored decision resumes an idle requester; it is not an active managed steer.
        // The steer path deliberately withdraws idle input, so use the existing claimed, durable
        // noncomposer start instead. No draft, workflow, provider permission or link is borrowed.
        if !session.runState.isActive {
            guard await windowIsOpen(), await bridge.presenterIsCurrent(), scope.sessions[tabID] === session,
                  !session.runState.isActive, stopFence.permitsStart(of: session),
                  let target = bridge.makeTarget(tabID, session),
                  target.route == .existingAgentSession, target.expectedSourceAgentSessionID == expectedSessionID
            else { return .retry }
            let attempt = AgentComposerSubmitAttempt(
                id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
            )
            guard case let .claimed(claim) = bridge.claim(attempt) else { return .retry }
            let sessionIsCurrent: () -> Bool = {
                self.routeID == endpoint.windowID && !self.route.isClosing
                    && self.scope.sessions[tabID] === session && stopFence.permitsStart(of: session)
                    && self.w25RequiredLinks.agentSessionLinkObserverEndpoint(tabID: tabID) == endpoint
                    && !deletion.isPermanentlyDeleted(sessionID: expectedSessionID)
                    && !deletion.isDeletionInProgress(sessionID: expectedSessionID)
                    && AgentSessionLinkDeliveryReadiness.failure(snapshot: AgentSessionLinkExecutionRuntime.agentSessionLinkDeliveryReadinessSnapshot(
                        session: session, endpointMatchesGrant: true, isClosing: false, ignoresComposerSubmissionInFlight: true
                    )) == nil
            }
            let isCurrent: () -> Bool = {
                sessionIsCurrent() && self.scope.submissions.isCurrent(claim)
            }
            let revalidateWindow: () async throws -> Void = {
                guard await windowIsOpen(), isCurrent() else { throw CancellationError() }
            }
            let outcome: AgentSessionLinkSendTransactionOutcome = if let persistedItemID, let acceptedAt {
                await w25RequiredLinks.startPersistedNoncomposerTurn(
                    session: session, tabID: tabID, claim: claim, savedItemID: persistedItemID,
                    acceptedAt: acceptedAt, providerMessage: text, stopFence: stopFence,
                    revalidateBeforeDispatch: revalidateWindow, dispatchIsCurrent: isCurrent
                )
            } else {
                await w25RequiredLinks.persistAndStartNoncomposerTurn(
                    session: session, tabID: tabID, workspaceID: endpoint.workspaceID,
                    claim: claim, displayText: text, providerMessage: text, workflow: nil,
                    attribution: nil, delegationDecisionBatch: batch, stopFence: stopFence,
                    revalidateBeforeDispatch: revalidateWindow, dispatchIsCurrent: isCurrent
                )
            }
            let result = Self.w25DelegationDecisionOutcome(outcome)
            // `persistAndStartNoncomposerTurn` releases `claim` before returning `.persistenceIndeterminate`,
            // so check session/window currency without requiring the already-released submit claim.
            if case .indeterminate = result, !Task.isCancelled, sessionIsCurrent() {
                AgentSessionComposerSubmitRuntime.recordIndeterminateApprovalSave(for: session)
            }
            return result
        }
        let submission = w25SubmitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: text,
            attachmentsToSend: [], taggedFilesToSend: [], activeWorkflow: nil,
            managedTurn: AgentNoncomposerTurn(
                endpoint: endpoint, providerText: text, sink: AgentSessionLinkManagedSteerSink()
            ),
            delegationDecisionBatch: batch,
            stopFence: AgentRunStartStopFence(session: session), isLocalComposerInput: false, bridge: bridge
        )
        if case .submitted = submission {
            return .submitted
        }
        return .retry
    }

    nonisolated static func w25DelegationDecisionOutcome(_ outcome: AgentSessionLinkSendTransactionOutcome) -> DelegationDecisionDeliveryOutcome {
        switch outcome {
        case .blocked(.persistenceIndeterminate): .indeterminate
        case .blocked: .retry
        case let .delivered(delivery) where delivery.deliveryState == .persisted || delivery.deliveryState == .runStartFailed: .persisted(delivery)
        case .delivered: .submitted
        }
    }

    func w25RuntimeInputEnvironmentSource(
        hadWorkspaceOwner: Bool, workspace: @escaping () -> (id: UUID?, available: Bool)
    ) -> () -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment {
        { [weak scope, settings = modelRouterSettingsStore, tools = route.toolExecutionRuntime] in
            let workspaceID = workspace().id ?? (hadWorkspaceOwner ? nil : scope?.persistence.composition?.workspace()?.id)
            return .init(
                workspaceID: workspaceID,
                resourcesAreCurrent: { [weak scope] in
                    let current = workspace()
                    if current.available { return current.id == workspaceID }
                    return !hadWorkspaceOwner && scope?.persistence.composition?.workspace()?.id == workspaceID
                },
                settings: settings, tools: tools
            )
        }
    }

    func w25SubmitNoncomposerSteer(
        tabID: UUID, session: AgentTabSession, displayText: String, turn: AgentNoncomposerTurn, route: AgentSessionLinkManagedSteerRoute,
        workflow: AgentWorkflowDefinition?, environment: AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        originatingCommand: AgentSessionRuntimeStore.Command?
    ) -> Bool {
        w25RequiredLinks.submitNoncomposerSteer(
            tabID: tabID, session: session, displayText: displayText, turn: turn, route: route, workflow: workflow,
            environment: environment, originatingCommand: originatingCommand
        )
    }

    func w25ManagedSteerRoute(for session: AgentTabSession) -> AgentSessionLinkManagedSteerRoute? {
        w25RequiredLinks.agentSessionLinkManagedSteerRoute(for: session)
    }

    func w25ProviderInputRuntime(legacy: @AgentSessionActor () -> AgentSessionProviderInputRuntime) -> AgentSessionProviderInputRuntime {
        if let input = scope.installedProviderInput { return input }
        precondition(workspaceActivation == nil, "Compose canonical provider input before attaching presentation.")
        return legacy()
    }

    func w25HandoffRuntime() -> AgentSessionHandoffRuntime {
        scope.handoff
    }

    func w25PrepareResumeRecoveryHandoff(
        for session: AgentTabSession, environment: AgentSessionLinkExecutionRuntime.ManagedInputEnvironment,
        command: AgentSessionRuntimeStore.Command?, sourceTitle: String
    ) async -> AgentSessionHandoffRuntime.RecoveryResult {
        await w25RequiredLinks.prepareResumeRecoveryHandoff(
            for: session, sourceTitle: sourceTitle, environment: environment, command: command
        )
    }

    func w25AugmentUserMessageForProviderSend(
        _ text: String, attachments: [AgentFileAttachment], taggedFileAttachments: [AgentTaggedFileAttachment],
        agent: AgentProviderKind?, session: AgentTabSession?, activeTabID: UUID?, fallbackAgent: AgentProviderKind,
        workspacePaths: [String], ignoresPendingHandoff: Bool, skipsSlashExpansion: Bool,
        shouldPublishCatalog: @escaping @Sendable () async -> Bool, bridge: W25PreparedTurnBridge
    ) async -> (text: String, failures: [AgentSessionProviderInputRuntime.ExplicitFileFailure], shouldDeliverFailures: Bool) {
        let generation = session?.bindingTransitionGeneration
        let installedTabID = session.flatMap { scope.sessions[$0.tabID] === $0 ? $0.tabID : nil }
        func runtimeIsCurrent() -> Bool {
            guard !Task.isCancelled, session?.bindingTransitionGeneration == generation else { return false }
            return installedTabID.map { scope.sessions[$0] === session } ?? true
        }
        guard await shouldPublishCatalog(), runtimeIsCurrent() else { return (text, [], false) }
        var taggedFileFailures: [AgentSessionProviderInputRuntime.ExplicitFileFailure] = []
        let effectiveAgent = agent ?? session?.selectedAgent ?? activeTabID.flatMap { scope.sessions[$0]?.selectedAgent } ?? fallbackAgent
        let providerText = await w25ProviderInputRuntime(legacy: bridge.providerInput).augmentUserMessage(
            text, attachments: attachments, taggedFileAttachments: taggedFileAttachments, agent: effectiveAgent, workspacePaths: workspacePaths,
            workspace: {
                guard await shouldPublishCatalog(), runtimeIsCurrent() else { return nil }
                return await bridge.workspaceSource(session?.tabID ?? activeTabID, session)
            },
            session: session, handoff: scope.handoff, ignoresPendingHandoff: ignoresPendingHandoff, skipsSlashExpansion: skipsSlashExpansion,
            isCurrent: runtimeIsCurrent, onTaggedFileFailures: { taggedFileFailures = $0 }
        )
        let shouldDeliverFailures = await shouldPublishCatalog() && runtimeIsCurrent()
        return (providerText, taggedFileFailures, shouldDeliverFailures)
    }
}
