import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    struct W25UserTurnBridge {
        let prepared: W25PreparedTurnBridge
        let availability: AgentModelCatalog.AvailabilityContext
        let materialize: @Sendable (UUID) async -> AgentTabSession
        let unavailableMessage: @Sendable (AgentProviderKind) -> String
        let retireTimedOutStop: @AgentSessionActor (AgentTabSession) -> Bool
        let refreshSkills: @Sendable () -> Void
        let codexFenceMessage: @Sendable () -> String?
        let hydrate: @Sendable (UUID, AgentTabSession) async -> Void
        let isMarkedActive: @Sendable (UUID) async -> Bool
        let setMarkedActive: @Sendable (UUID, Bool) async -> Void
        let publishRunStart: @Sendable (UUID, ObjectIdentifier) async -> Void
        let clearMarkedActive: @Sendable (UUID) async -> Void
        let initializeRunService: @Sendable () async -> Void
    }

    func w25AppendOptimisticGoalObjectiveUserBubbleIfNeeded(
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: AgentTabSession,
        workflow: AgentWorkflowDefinition?,
        composerOrigin: AgentUserInputOrigin? = nil
    ) {
        guard case let .setObjective(objective) = action else { return }
        AgentSessionComposerSubmitRuntime.appendGoalObjective(objective, to: session, workflow: workflow, local: composerOrigin == .localComposer)
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session.tabID)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
    }

    func w25BeginNativeSlashControlProgressIfNeeded(
        command: CodexAgentModeCoordinator.NativeSlashCommand,
        action: CodexAgentModeCoordinator.GoalSlashAction?,
        session: AgentTabSession, bridge: W25UserTurnBridge
    ) async -> AgentSessionComposerSubmitRuntime.NativeControlProgressRestoreState? {
        guard command == .goal else { return nil }
        let progressText = switch action ?? .show {
        case .setObjective:
            "Setting Codex goal…"
        case .show:
            "Loading Codex goal…"
        case .pause:
            "Pausing Codex goal…"
        case .resume:
            "Resuming Codex goal…"
        case .clear:
            "Clearing Codex goal…"
        }
        let restoreState = await AgentSessionComposerSubmitRuntime.beginNativeControlProgress(
            progressText, for: session, wasMarkedActive: bridge.isMarkedActive(session.tabID)
        )
        await bridge.setMarkedActive(session.tabID, true)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
        return restoreState
    }

    private func w25FinishNativeSlashControlProgress(
        _ restoreState: AgentSessionComposerSubmitRuntime.NativeControlProgressRestoreState?,
        session: AgentTabSession?, bridge: W25UserTurnBridge
    ) async {
        guard let restoreState, let session,
              let restored = AgentSessionComposerSubmitRuntime.finishNativeControlProgress(restoreState, for: session) else { return }
        if restored {
            if restoreState.wasMarkedActiveInTabs {
                await bridge.publishRunStart(restoreState.tabID, ObjectIdentifier(session))
            } else {
                await bridge.clearMarkedActive(restoreState.tabID)
            }
        }
        scope.presentation.requestUIRefresh(for: session, urgent: true)
    }

    func w25SubmitNativeSlashCommandAfterHydration(
        tabID: UUID,
        invocation: W25ResolvedSlashCommand,
        selectedWorkflowForGoal: AgentWorkflowDefinition?,
        progressRestoreState: AgentSessionComposerSubmitRuntime.NativeControlProgressRestoreState?,
        inputIsCurrent: @Sendable () async -> Bool, bridge: W25UserTurnBridge
    ) async -> CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? {
        guard let session = scope.sessions[tabID] else { return nil }
        let bindingToken = session.currentRestorationBindingToken
        let semanticRunState = progressRestoreState?.previousRunState ?? session.runState
        if !semanticRunState.isActive || (session.activeAgentSessionID != nil && !session.hasLoadedPersistedState) {
            await bridge.hydrate(tabID, session)
        }
        guard let hydratedSession = scope.sessions[tabID], hydratedSession === session,
              hydratedSession.currentRestorationBindingToken == bindingToken
        else {
            await w25FinishNativeSlashControlProgress(progressRestoreState, session: scope.sessions[tabID], bridge: bridge)
            return nil
        }
        guard !Task.isCancelled, await inputIsCurrent(), scope.sessions[tabID] === hydratedSession,
              hydratedSession.currentRestorationBindingToken == bindingToken
        else {
            await w25FinishNativeSlashControlProgress(progressRestoreState, session: hydratedSession, bridge: bridge)
            return nil
        }
        if let message = hydratedSession.operationAdmissionFailureMessage {
            await w25FinishNativeSlashControlProgress(progressRestoreState, session: hydratedSession, bridge: bridge)
            return .failed(message)
        }
        if invocation.command == .compact { await bridge.initializeRunService() }
        let result = await codexCoordinator.executeNativeSlashCommand(
            invocation.command,
            argumentsText: invocation.argumentsText,
            session: hydratedSession,
            selectedWorkflowForGoal: selectedWorkflowForGoal,
            semanticRunStateForControlCommand: progressRestoreState?.previousRunState
        )
        guard !Task.isCancelled, await inputIsCurrent(), scope.sessions[tabID] === hydratedSession,
              hydratedSession.currentRestorationBindingToken == bindingToken,
              hydratedSession.operationAdmissionFailureMessage == nil else { return nil }
        AgentSessionComposerSubmitRuntime.appendNativeControlResult(result, to: hydratedSession)
        scope.presentation.bindingChanged(hydratedSession)
        scope.persistence.scheduleSave(for: tabID)
        await w25FinishNativeSlashControlProgress(progressRestoreState, session: hydratedSession, bridge: bridge)
        return result
    }

    @discardableResult
    func w25SubmitUserTurn(
        text: String,
        tabID: UUID,
        codexAttemptID: UUID? = nil,
        steeredRun: W25MCPActiveDispatchWakeIdentity? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        isLocalComposerInput: Bool = true,
        providerSwitchClaim: AgentSessionComposerSubmitClaim? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        scheduledProviderSwitchSubmission: ((Task<W25TurnSubmissionResult, Never>) -> Void)? = nil,
        waitingInstructionReceipt: ((AgentSessionLinkManagedSteerSink) -> Void)? = nil,
        stopFence: AgentRunStartStopFence? = nil,
        bridge: W25UserTurnBridge
    ) async -> W25TurnSubmissionResult {
        let originatingHost = providerSwitchClaim?.canonicalHost
        let session: AgentTabSession
        let availability: AgentModelCatalog.AvailabilityContext
        if let claim = providerSwitchClaim, let originatingHost {
            guard let target = claim.cancellation.runTarget, target.tabID == tabID, claim.ownsInput(to: target),
                  let originatingAvailability = originatingHost.workspaceActivation?.modelAvailability
            else { return .blocked(message: bridge.prepared.staleMessage) }
            session = target
            availability = originatingAvailability
        } else {
            session = await bridge.materialize(tabID)
            availability = bridge.availability
        }
        guard stopFence?.permitsStart(of: session) != false else {
            return .blocked(message: bridge.prepared.staleMessage)
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftOrigin = providerSwitchClaim?.attempt.draftOrigin ?? .session
        let usesSessionAttachments = isLocalComposerInput && codexAttemptID == nil && remoteAttachments == nil && draftOrigin.usesSessionAttachments
        let attachmentsToSend = usesSessionAttachments ? session.pendingFileAttachments : (remoteAttachments ?? [])
        let taggedFilesToSend = usesSessionAttachments ? session.pendingTaggedFileAttachments : []
        guard !trimmedText.isEmpty || !attachmentsToSend.isEmpty || !taggedFilesToSend.isEmpty else {
            return .blocked(message: "")
        }
        if trimmedText == "/compact", isLocalComposerInput, codexAttemptID == nil, attachmentsToSend.isEmpty, taggedFilesToSend.isEmpty {
            let owner = originatingHost?.scope ?? scope
            // Only the loaded session knows whether a switch is waiting.
            if session.activeAgentSessionID != nil, !session.hasLoadedPersistedState {
                await bridge.hydrate(tabID, session)
                guard await bridge.prepared.presenterIsCurrent(), owner.sessions[tabID] === session,
                      providerSwitchClaim?.ownsInput(to: session) != false, stopFence?.permitsStart(of: session) != false
                else { return .blocked(message: bridge.prepared.staleMessage) }
            }
            if AgentSessionComposerSubmitRuntime.answersCompactBeforeFirstMessage(trimmedText, in: session, scope: owner) {
                bridge.prepared.recordResult(.submitted, providerSwitchClaim)
                return .submitted
            }
        }
        let nativeSlashCommand = w25ResolvedNativeSlashCommand(in: trimmedText, session: session)
        // A control command sends no message, so it cannot start the empty thread this needs.
        if nativeSlashCommand?.command.behavior == .controlPlane, AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            return .blocked(message: AgentSessionLinkSendFailure.providerSwitchUnconfirmed.message)
        }
        if remoteInterviewFirst == true, nativeSlashCommand?.command.behavior == .controlPlane {
            return .blocked(message: "Interview first requires a message that starts an agent turn.")
        }
        if let nativeSlashCommand,
           nativeSlashCommand.command == .computerUse,
           CodexComputerUseWorkflow.isOffCommand(argumentsText: nativeSlashCommand.argumentsText)
        {
            guard isLocalComposerInput, codexAttemptID == nil else {
                return .blocked(message: "Computer Use accepts only local-user input.")
            }
            guard attachmentsToSend.isEmpty, taggedFilesToSend.isEmpty else {
                return .blocked(message: "/computer-use off does not accept attachments or tagged files.")
            }
            // Off is local control: no hydration, provider input, or companion availability
            // is required. Fence immediately, including while native startup is suspended.
            let releaseAdmission = AgentSessionComposerSubmitRuntime.beginComputerUseRevocation(for: session)
            let binding = session.currentRestorationBindingToken
            let cancellation = providerSwitchClaim?.cancellation
            Task { [weak self] in
                defer { releaseAdmission() }
                guard let self else { return }
                await codexCoordinator.revokeCodexComputerUse(session: session, reason: "user-off")
                guard !Task.isCancelled, await bridge.prepared.presenterIsCurrent(), scope.sessions[tabID] === session, session.currentRestorationBindingToken == binding,
                      cancellation?.isWithdrawn != true, session.operationAdmissionFailureMessage == nil else { return }
                AgentSessionComposerSubmitRuntime.recordComputerUseRevocation(for: session)
                scope.presentation.requestUIRefresh(for: session, urgent: true)
                scope.persistence.scheduleSave(for: tabID)
            }
            return .submitted
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: availability) else {
            return .blocked(message: bridge.unavailableMessage(session.selectedAgent))
        }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
           !bridge.retireTimedOutStop(session)
        {
            return .blocked(message: "Stopping this run…")
        }
        if session.selectedAgent == .codexExec, let message = bridge.codexFenceMessage() {
            return .blocked(message: message)
        }

        if originatingHost == nil || originatingHost === self {
            bridge.refreshSkills()
        }

        let restorationSelectedWorkflow = session.selectedWorkflow
        let activeWorkflow = session.selectedWorkflow
        let restorationSelectedWorkflowMutationGeneration = session.userWorkflowSelectionMutationGeneration
        let nativePreparedTurn: W25PreparedSlashTurn?
        if let nativeSlashCommand {
            if let validationFailure = w25ValidateNativeSlashCommandUsage(
                nativeSlashCommand,
                session: session,
                attachments: attachmentsToSend,
                taggedFiles: taggedFilesToSend,
                activeWorkflow: activeWorkflow
            ) {
                return validationFailure
            }
            switch nativeSlashCommand.command.behavior {
            case .controlPlane:
                let goalAction: CodexAgentModeCoordinator.GoalSlashAction? = nativeSlashCommand.command == .goal
                    ? CodexGoalSlashPolicy.goalSlashAction(from: nativeSlashCommand.argumentsText)
                    : nil
                let progressRestoreState = await w25BeginNativeSlashControlProgressIfNeeded(
                    command: nativeSlashCommand.command,
                    action: goalAction,
                    session: session, bridge: bridge
                )
                w25RequiredLinks.agentSelfCompactCancelForAcceptedLocalInput(session)
                w25AppendOptimisticGoalObjectiveUserBubbleIfNeeded(
                    action: goalAction,
                    session: session,
                    workflow: activeWorkflow,
                    composerOrigin: isLocalComposerInput && codexAttemptID == nil ? composerOrigin : nil
                )
                bridge.prepared.recordResult(.submitted, providerSwitchClaim)
                let bindingToken = session.currentRestorationBindingToken
                let cancellation = providerSwitchClaim?.cancellation
                Task { [weak self] in
                    var result: CodexAgentModeCoordinator.NativeSlashCommandExecutionResult? = nil
                    defer {
                        if let codexAttemptID {
                            let state: CodexSteerAckTracker.TerminalState = if Task.isCancelled || cancellation?.isWithdrawn == true {
                                .cancelled
                            } else if let result {
                                switch result {
                                case .succeeded: .controlAccepted
                                case let .failed(message): .failed(message: message)
                                }
                            } else if self?.scope.sessions[tabID] !== session || session.currentRestorationBindingToken != bindingToken {
                                .stale(reason: "The tab session changed during the native Codex slash command.")
                            } else {
                                .stale(reason: "Native Codex slash command could not be delivered.")
                            }
                            AgentSessionComposerSubmitRuntime.resolveCodexInput(codexAttemptID, state: state, for: session)
                        }
                    }
                    guard let self else { return }
                    if let codexAttemptID {
                        guard await AgentSessionComposerSubmitRuntime.awaitCodexInputAuthorization(codexAttemptID, for: session) else { return }
                    }
                    guard !Task.isCancelled, await bridge.prepared.presenterIsCurrent(), scope.sessions[tabID] === session,
                          session.currentRestorationBindingToken == bindingToken, cancellation?.isWithdrawn != true else { return }
                    result = await w25SubmitNativeSlashCommandAfterHydration(
                        tabID: tabID,
                        invocation: nativeSlashCommand,
                        selectedWorkflowForGoal: activeWorkflow,
                        progressRestoreState: progressRestoreState,
                        inputIsCurrent: { await cancellation?.isWithdrawn != true }, bridge: bridge
                    )
                }
                return .submitted
            case .userTurnWrapper:
                nativePreparedTurn = w25PrepareNativeSlashPreparedUserTurn(nativeSlashCommand)
            }
        } else {
            nativePreparedTurn = nil
        }
        if nativePreparedTurn == nil,
           let message = w25SlashSkillUsageFailure(in: trimmedText, activeWorkflow: activeWorkflow, agentKind: session.selectedAgent, input: bridge.prepared.providerInput())
        {
            return .blocked(message: message)
        }

        // If no explicit workflow but a slash-skill is present, create a display-only
        // workflow for the chat bubble so the user sees which skill was used.
        // template is nil → wrapUserText is a no-op; actual expansion happens later
        // via expandSlashSkillInvocationIfNeeded in the augmentation path.
        let bubbleWorkflow: AgentWorkflowDefinition? = {
            if let nativePreparedTurn {
                return nativePreparedTurn.bubbleWorkflow
            }
            if activeWorkflow != nil {
                return activeWorkflow
            }
            let input = originatingHost?.scope.installedProviderInput ?? bridge.prepared.providerInput()
            guard let invocation = input.resolvedSlashSkillInvocations(in: trimmedText, agentKind: session.selectedAgent).first else { return nil }
            return invocation.definition.asBubbleWorkflowDefinition()
        }()

        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: (originatingHost ?? self).effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) { return .blocked(message: reason.message) }

        if AgentSessionAttachmentRuntime.refusesFiles(attachmentsToSend, for: session, links: originatingHost?.scope.linkExecution ?? w25RequiredLinks) {
            return .blocked(message: AgentSessionAttachmentRuntime.activeSendRefusalMessage)
        }

        // An unloaded payload may restore a pending switch. Its composer remains untouched until
        // hydration and actual input admission finish.
        if originatingHost == nil, usesSessionAttachments, session.pendingHandoff.providerSwitchDelivery == nil,
           !(isLocalComposerInput && codexAttemptID == nil && !taggedFilesToSend.isEmpty),
           session.activeAgentSessionID == nil || session.hasLoadedPersistedState
        {
            AgentSessionComposerSubmitRuntime.consumeStagedComposerInput(for: session)
            bridge.prepared.publishWorkflow(tabID, nil)
        }

        if session.activeAgentSessionID != nil, !session.hasLoadedPersistedState {
            bridge.prepared.codexLog("[AgentModeVM][RunID] deferring send until hydration completes for tab \(tabID)")
            guard let sessionID = session.activeAgentSessionID,
                  case let .unique(originalWriter) = scope.store.resolveWriter(sessionID: sessionID),
                  originalWriter.scope === scope, originalWriter.session === session,
                  originalWriter.isCurrent, !originalWriter.scope.isRetiring
            else { return .blocked(message: bridge.prepared.staleMessage) }
            w25RequiredLinks.agentSelfCompactCancelForAcceptedLocalInput(session)
            let stopFence = stopFence ?? AgentRunStartStopFence(session: session)
            // This operation-local task retains its original owner until hydration settles;
            // do not store it as a persistent session-owned task.
            let deferred = Task<W25TurnSubmissionResult, Never> { [weak self] in
                guard let self else { return .blocked(message: bridge.prepared.staleMessage) }
                return await w25SubmitUserTurnAfterHydration(
                    tabID: tabID,
                    originalWriter: originalWriter,
                    trimmedText: trimmedText,
                    attachmentsToSend: attachmentsToSend,
                    taggedFilesToSend: taggedFilesToSend,
                    activeWorkflow: bubbleWorkflow,
                    nativePreparedTurn: nativePreparedTurn,
                    codexAttemptID: codexAttemptID,
                    steeredRun: steeredRun,
                    rawDraftText: rawDraftText,
                    composerOrigin: composerOrigin,
                    restorationSelectedWorkflow: restorationSelectedWorkflow,
                    restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    stopFence: stopFence,
                    isLocalComposerInput: isLocalComposerInput,
                    remoteInterviewFirst: remoteInterviewFirst,
                    providerSwitchClaim: providerSwitchClaim, bridge: bridge
                )
            }
            scheduledProviderSwitchSubmission?(deferred)
            return .submitted
        }

        return w25SubmitPreparedUserTurn(
            tabID: tabID,
            session: session,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: bubbleWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            steeredRun: steeredRun,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            stopFence: stopFence,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: scheduledProviderSwitchSubmission,
            waitingInstructionReceipt: waitingInstructionReceipt, bridge: bridge.prepared
        )
    }

    @discardableResult
    func w25SubmitUserTurnAfterHydration(
        tabID: UUID,
        originalWriter: AgentSessionRuntimeStore.Writer,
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
        stopFence: AgentRunStartStopFence,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchClaim: AgentSessionComposerSubmitClaim? = nil,
        bridge: W25UserTurnBridge
    ) async -> W25TurnSubmissionResult {
        let session = originalWriter.session
        guard await bridge.prepared.presenterIsCurrent(), originalWriter.scope === scope, scope.sessions[tabID] === session,
              originalWriter.ownsPersistentClaim
        else { return .blocked(message: bridge.prepared.staleMessage) }
        func rejected(_ message: String) -> W25TurnSubmissionResult {
            if isLocalComposerInput, originalWriter.ownsPersistentClaim, scope.sessions[tabID] === session,
               providerSwitchClaim?.cancellation.isWithdrawn != true
            {
                let submittedDraft = rawDraftText ?? trimmedText
                _ = w25RestoreRejectedManualSubmissionComposerState(
                    tabID: tabID, session: session,
                    draftText: scope.drafts.text(for: tabID) == submittedDraft ? "" : submittedDraft,
                    attachments: attachmentsToSend, taggedFiles: taggedFilesToSend,
                    workflow: restorationSelectedWorkflow,
                    workflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
                    message: message, originalScope: nil
                ) { workflow in Task { await bridge.prepared.publishWorkflowAsync(tabID, workflow) } }
            }
            return .blocked(message: message)
        }
        guard originalWriter.isCurrent, !originalWriter.scope.isRetiring else {
            return rejected(bridge.prepared.staleMessage)
        }
        guard !Task.isCancelled, stopFence.permitsStart(of: session) else {
            return rejected("This scheduled run was cancelled by Stop.")
        }
        if session.selectedAgent == .codexExec, let message = bridge.codexFenceMessage() {
            return rejected(message)
        }
        await bridge.hydrate(tabID, session)
        guard await bridge.prepared.presenterIsCurrent(), originalWriter.isCurrent, scope.sessions[tabID] === session,
              providerSwitchClaim?.ownsInput(to: session) != false
        else {
            return rejected(bridge.prepared.staleMessage)
        }
        let hydratedSession = session
        guard !Task.isCancelled, stopFence.permitsStart(of: hydratedSession)
        else { return rejected("This scheduled run was cancelled by Stop.") }
        if let message = hydratedSession.operationAdmissionFailureMessage { return rejected(message) }
        guard case .success = originalWriter.admitCommand() else {
            return rejected(bridge.prepared.staleMessage)
        }
        let carriedSwitch = hydratedSession.pendingHandoff.providerSwitchDelivery != nil
        var pending: Task<W25TurnSubmissionResult, Never>?
        let immediate = w25SubmitPreparedUserTurn(
            tabID: tabID,
            session: hydratedSession,
            trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend,
            taggedFilesToSend: taggedFilesToSend,
            activeWorkflow: activeWorkflow,
            nativePreparedTurn: nativePreparedTurn,
            codexAttemptID: codexAttemptID,
            steeredRun: steeredRun,
            rawDraftText: rawDraftText,
            composerOrigin: composerOrigin,
            restorationSelectedWorkflow: restorationSelectedWorkflow,
            restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            stopFence: stopFence,
            isLocalComposerInput: isLocalComposerInput,
            remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim,
            scheduledProviderSwitchSubmission: { pending = $0 }, bridge: bridge.prepared
        )
        let result: W25TurnSubmissionResult = if let pending {
            await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
        } else { immediate }
        if case let .blocked(message) = result { return rejected(message) }
        guard result == .submitted else { return result }
        guard !Task.isCancelled, originalWriter.ownsPersistentClaim, scope.sessions[tabID] === session,
              stopFence.permitsStart(of: session), providerSwitchClaim?.ownsInput(to: session) != false else { return result }
        if !carriedSwitch {
            // Consume only the submitted snapshot, never B/W2 added while A/W1 was hydrating.
            let clearWorkflow = isLocalComposerInput
                && hydratedSession.userWorkflowSelectionMutationGeneration == restorationSelectedWorkflowMutationGeneration
                && hydratedSession.selectedWorkflow == restorationSelectedWorkflow
            AgentSessionComposerSubmitRuntime.consumeStagedComposerInput(
                for: hydratedSession, attachments: attachmentsToSend, tags: taggedFilesToSend, clearWorkflow: clearWorkflow
            )
            if clearWorkflow { await bridge.prepared.publishWorkflowAsync(tabID, nil) }
        }
        return result
    }

    /// Scheduled attachment admission must remain joined to the composer claim, just like
    /// provider-switch admission; `.submitted` from the synchronous ingress is only scheduling.
    func w25SubmitClaimedOrdinaryUserTurn(
        text: String, tabID: UUID, session: AgentTabSession, claim: AgentSessionComposerSubmitClaim, rawDraftText: String,
        composerOrigin: AgentUserInputOrigin, stopFence: AgentRunStartStopFence? = nil, bridge: W25UserTurnBridge
    ) async -> W25TurnSubmissionResult {
        guard !Task.isCancelled, await bridge.prepared.presenterIsCurrent(), scope.sessions[tabID] === session, claim.ownsInput(to: session),
              claim.keepsModelSelection(of: session), stopFence?.permitsStart(of: session) != false
        else {
            return .blocked(message: bridge.prepared.staleMessage)
        }
        var pending: Task<W25TurnSubmissionResult, Never>?
        let immediate = await w25SubmitUserTurn(
            text: text, tabID: tabID, rawDraftText: rawDraftText, composerOrigin: composerOrigin,
            providerSwitchClaim: claim, scheduledProviderSwitchSubmission: { pending = $0 }, stopFence: stopFence, bridge: bridge
        )
        if let pending {
            return await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
        }
        return immediate
    }

    /// A Claude effort the session has not stored yet is resolved first, as its first reader would do.
    func w25ComposerModelSelection(of session: AgentTabSession, claim: AgentSessionComposerSubmitClaim) -> AgentComposerModelSelection {
        if session.selectedAgent.usesClaudeTooling {
            _ = (claim.canonicalHost?.claudeCoordinator ?? claudeCoordinator).currentClaudeEffortLevel(for: session)
        }
        return session.composerModelSelection
    }

    func w25IsFreshFirstSendDestination(_ session: AgentTabSession) -> Bool {
        session.isEmptyFirstSendDestination
            && session.selectedWorkflow == nil
    }

    func w25PreflightInitialUserTurn(
        text: String, session: AgentTabSession, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin, bridge: W25UserTurnBridge
    ) -> W25TurnSubmissionResult? {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = draftOrigin.usesSessionAttachments ? session.pendingFileAttachments : []
        let taggedFiles = draftOrigin.usesSessionAttachments ? session.pendingTaggedFileAttachments : []
        guard !trimmedText.isEmpty || !attachments.isEmpty || !taggedFiles.isEmpty else {
            return .blocked(message: "")
        }
        if let message = session.operationAdmissionFailureMessage {
            return .blocked(message: message)
        }
        guard AgentModelCatalog.isAgentAvailable(session.selectedAgent, availability: bridge.availability) else {
            return .blocked(message: bridge.unavailableMessage(session.selectedAgent))
        }
        let workflow = session.selectedWorkflow
        if let workflow, w25ResolvedNativeSlashCommand(in: trimmedText, session: session) == nil,
           case let .unavailable(reason) = w25EffectiveWorkflowAvailability(workflow, session: session)
        {
            return .blocked(message: reason.message)
        }
        if let nativeSlashCommand = w25ResolvedNativeSlashCommand(in: trimmedText, session: session),
           let validationFailure = w25ValidateNativeSlashCommandUsage(
               nativeSlashCommand,
               session: session,
               attachments: attachments,
               taggedFiles: taggedFiles,
               activeWorkflow: workflow,
               deferComputerUseRuntimeCheckUntilArming: true
           )
        {
            return validationFailure
        }
        if w25ResolvedNativeSlashCommand(in: trimmedText, session: session) == nil,
           let message = w25SlashSkillUsageFailure(in: trimmedText, activeWorkflow: workflow, agentKind: session.selectedAgent, input: bridge.prepared.providerInput())
        {
            return .blocked(message: message)
        }
        return nil
    }

    func w25IsReadyForInitialNewWorktreeCommit(_ session: AgentTabSession) -> Bool {
        AgentSessionWorktreeRuntime.isReadyForInitialWorktreeCommit(session)
    }

    struct W25LocalComposerBridge {
        let projectBinding: @Sendable (UUID, UUID, UUID) async -> Void
        let movePending: @Sendable (UUID, UUID) async -> Void
        let armComputerUse: @Sendable (AgentTabSession, @escaping @Sendable () async -> Bool) async -> String?
    }

    func w25SendFromForegroundDraft(
        _ text: String, claim: AgentSessionComposerSubmitClaim, host: AgentSessionRuntimeHost, draft: ComposeTabState, bridge: W25UserTurnBridge, local: W25LocalComposerBridge
    ) async -> W25TurnSubmissionResult {
        let session = claim.sourceSession
        guard let workspaceID = host.workspaceActivation?.key.owner.workspaceID else {
            return .blocked(message: "This draft’s workspace is unavailable.")
        }
        if let blocked = w25PreflightInitialUserTurn(text: text, session: session, draftOrigin: .session, bridge: bridge) { return blocked }
        func projectSavedBinding() async {
            guard session.permitsBoundOperationAndSave, let binding = session.persistentSessionBindingIdentity,
                  binding.workspaceID == workspaceID, claim.cancellation.sourceWriterIdentity?.sessionID == binding.sessionID
            else { return }
            await local.projectBinding(binding.tabID, binding.sessionID, workspaceID)
            if await bridge.prepared.presenterIsCurrent(), scope.sessions[session.tabID] === session {
                scope.presentation.bindingChanged(session)
            }
        }
        let prepared: (command: AgentSessionRuntimeStore.Command, stopFence: AgentRunStartStopFence)
        do {
            prepared = try await host.prepareFreshCreation(submission: claim, draftCarrier: draft)
        } catch {
            await projectSavedBinding()
            if Task.isCancelled || claim.cancellation.isWithdrawn { return .blocked(message: "") }
            return .blocked(message: (error as? LocalizedError)?.errorDescription ?? "Couldn’t send this message. Your draft was kept.")
        }
        guard !Task.isCancelled, !claim.cancellation.isWithdrawn else { return .blocked(message: "") }
        guard claim.scope.submissions.isCurrent(claim), prepared.command.isCurrent,
              prepared.command.writer.session === session, prepared.stopFence.permitsStart(of: session),
              scope.sessions[session.tabID] === session, session.persistentSessionBindingIdentity == prepared.command.writer.binding
        else { return .blocked(message: bridge.prepared.staleMessage) }
        await projectSavedBinding()
        return await w25SubmitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: session.tabID, stopFence: prepared.stopFence, bridge: bridge, local: local
        )
    }

    /// Local consent belongs to the validated destination, not the source tab that
    /// supplied the draft. Raw MCP/delivered submissions never pass through this seam.
    func w25SubmitClaimedComposerUserTurn(
        text: String,
        claim: AgentSessionComposerSubmitClaim,
        session: AgentTabSession,
        destinationTabID: UUID,
        stopFence: AgentRunStartStopFence? = nil, bridge: W25UserTurnBridge, local: W25LocalComposerBridge
    ) async -> W25TurnSubmissionResult {
        let binding = session.persistentSessionBindingIdentity
        func inputIsCurrent() -> Bool {
            !Task.isCancelled && scope.sessions[destinationTabID] === session && session.persistentSessionBindingIdentity == binding
                && claim.ownsInput(to: session) && stopFence?.permitsStart(of: session) != false
        }
        guard await bridge.prepared.presenterIsCurrent(), inputIsCurrent() else {
            return .blocked(message: bridge.prepared.staleMessage)
        }
        await local.movePending(claim.attempt.id, destinationTabID)
        guard await bridge.prepared.presenterIsCurrent(), inputIsCurrent() else { return .blocked(message: bridge.prepared.staleMessage) }
        if let invocation = w25ResolvedNativeSlashCommand(in: text, session: session),
           invocation.command == .computerUse,
           !CodexComputerUseWorkflow.isOffCommand(argumentsText: invocation.argumentsText)
        {
            if let message = await local.armComputerUse(session, { await AgentSessionActor.run { inputIsCurrent() } }) {
                return .blocked(message: message)
            }
            guard await bridge.prepared.presenterIsCurrent(), inputIsCurrent() else {
                return .blocked(message: bridge.prepared.staleMessage)
            }
        }
        guard await bridge.prepared.presenterIsCurrent(), inputIsCurrent() else {
            return .blocked(message: bridge.prepared.staleMessage)
        }
        return await w25SubmitClaimedOrdinaryUserTurn(
            text: text, tabID: destinationTabID, session: session, claim: claim,
            rawDraftText: claim.attempt.rawDraftSnapshot, composerOrigin: .localComposer, stopFence: stopFence, bridge: bridge
        )
    }

    private typealias InitialNewWorktreePreparationError = AgentSessionWorktreeRuntime.InitialPreparationError

    func w25PrepareInitialExecutionLocation(
        _ choice: AgentInitialStartLocation,
        for session: AgentTabSession, hasWorkspaceResources: Bool,
        validating operationIsCurrent: @escaping () -> Bool,
        admit: @Sendable (UUID) async throws -> AgentSessionWorktreeRuntime.Admission,
        sessionName: (UUID) -> String
    ) async throws {
        guard let sessionID = session.activeAgentSessionID,
              hasWorkspaceResources
        else {
            throw InitialNewWorktreePreparationError.unavailable(
                "Execution location requires an active Git-backed project workspace. Select Work locally or open a Git workspace."
            )
        }
        guard !Task.isCancelled,
              w25IsReadyForInitialNewWorktreeCommit(session),
              operationIsCurrent()
        else {
            throw InitialNewWorktreePreparationError.unavailable(AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        func originIsCurrent() -> Bool {
            !Task.isCancelled && w25IsReadyForInitialNewWorktreeCommit(session) && operationIsCurrent()
        }
        let admission: AgentSessionWorktreeRuntime.Admission
        do {
            admission = try await admit(sessionID)
        } catch {
            guard originIsCurrent() else {
                throw InitialNewWorktreePreparationError.unavailable(AgentSessionComposerSubmitRuntime.staleTargetMessage)
            }
            throw error
        }
        guard originIsCurrent() else {
            throw InitialNewWorktreePreparationError.unavailable(AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        try await admission.command.writer.scope.worktrees.prepareInitialExecutionLocation(
            choice, admission: admission, sessionName: sessionName(session.tabID),
            operationIsCurrent: operationIsCurrent,
            revalidateResources: { try await admission.resources.validatePlacement?() }
        )
    }

    func w25DiscardFreshFirstSendDestinationIfPossible(
        _ tabID: UUID, claim: AgentSessionComposerSubmitClaim,
        isPinned: Bool, wasPresented: Bool, hasCarrier: Bool,
        closeCarrier: (@escaping @Sendable () async -> Bool) async -> Void, removeUncarriedSession: () async -> Void, focusSource: @Sendable (UUID) async -> Void
    ) async {
        let sourceTabID = claim.attempt.sourceTabID
        guard claim.scope === scope, tabID != sourceTabID, let session = scope.sessions[tabID],
              claim.cancellation.destination == nil || claim.cancellation.destination === session
        else { return }
        @AgentSessionActor @Sendable func ownsDiscard() -> Bool {
            claim.scope === scope && scope.sessions[tabID] === session && w25IsFreshFirstSendDestination(session)
                && session.draftText.isEmpty && !session.hasDraftIntake && !isPinned
        }
        guard ownsDiscard() else { return }
        if hasCarrier {
            await closeCarrier(ownsDiscard)
        } else {
            await removeUncarriedSession()
        }
        if wasPresented, claim.scope === scope, scope.sessions[sourceTabID] === claim.sourceSession {
            await focusSource(sourceTabID)
        }
    }

    func w25RemoveUnconfirmedOptimisticCodexUserItem(
        session: AgentTabSession, itemID: UUID, reason: String, originalScope: AgentSessionRuntimeStore.Scope, log: (String) -> Void
    ) {
        AgentSessionComposerSubmitRuntime.withdrawOptimisticCodexInput(for: session, itemID: itemID, scope: originalScope) {
            log("[AgentRunSteeringWake] removed unconfirmed Codex optimistic item tab=\(session.tabID) itemID=\(itemID) reason=\(reason)")
        }
    }

    struct W25FirstSendSourceSnapshot {
        let model: AgentComposerModelSelection
        let autoEditEnabled: Bool
        let selectedWorkflow: AgentWorkflowDefinition?
        let attachments: [AgentFileAttachment]
        let taggedFileAttachments: [AgentTaggedFileAttachment]
        let initialStartLocation: AgentInitialStartLocation
    }

    func w25FirstSendSourceSnapshot(session: AgentTabSession) -> W25FirstSendSourceSnapshot {
        .init(
            model: session.composerModelSelection, autoEditEnabled: session.autoEditEnabled, selectedWorkflow: session.selectedWorkflow,
            attachments: session.pendingFileAttachments, taggedFileAttachments: session.pendingTaggedFileAttachments,
            initialStartLocation: session.pendingInitialStartLocation
        )
    }

    func w25FirstSendSourceMatches(_ snapshot: W25FirstSendSourceSnapshot, tabID: UUID) -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        return snapshot.model == session.composerModelSelection
            && snapshot.autoEditEnabled == session.autoEditEnabled
            && snapshot.selectedWorkflow == session.selectedWorkflow
            && snapshot.attachments == session.pendingFileAttachments
            && snapshot.taggedFileAttachments == session.pendingTaggedFileAttachments
            && snapshot.initialStartLocation == session.pendingInitialStartLocation
    }

    func w25ApplyFirstSendSettings(_ snapshot: W25FirstSendSourceSnapshot, to session: AgentTabSession) {
        AgentSessionComposerSubmitRuntime.applyFirstSendSettings(snapshot.model, autoEditEnabled: snapshot.autoEditEnabled, to: session)
    }

    struct W25FirstSendExecutionBridge {
        let ensureReady: @Sendable (UUID) async -> ObjectIdentifier?
        let materialize: @Sendable (UUID) async -> ObjectIdentifier?
        let claim: @Sendable (AgentComposerSubmitAttempt) async -> AgentSessionComposerSubmitClaimResult
        let createTab: @Sendable (AgentSessionComposerSubmitClaim) async -> UUID?
        let rejectionReason: @Sendable (AgentComposerSubmitTarget, ObjectIdentifier) async -> String?
        let reject: @Sendable (AgentComposerSubmitTarget, String) async -> Void
        let syncComposer: @Sendable (UUID, Bool, Bool) async -> Void
        let applyBindings: @Sendable (UUID, ObjectIdentifier) async -> Void
        let movePending: @Sendable (UUID, UUID) async -> Void
        let hasWorkspaceResources: @Sendable () async -> Bool
        let admitWorktree: @Sendable (UUID) async throws -> AgentSessionWorktreeRuntime.Admission
        let sessionName: @Sendable (UUID) async -> String
        let discardInfo: @Sendable (UUID) async -> (current: Bool, pinned: Bool, hasCarrier: Bool, wasPresented: Bool)
        let closeCarrier: @Sendable (UUID, @escaping @Sendable () async -> Bool) async -> Void
        let removeUncarriedSession: @Sendable (UUID) async -> Void
        let focusSource: @Sendable (UUID) async -> Void
    }

    private func w25PendingUserTurnState(from session: AgentTabSession) -> W25PendingTurnState {
        .init(
            workflow: session.selectedWorkflow, attachments: session.pendingFileAttachments,
            taggedFileAttachments: session.pendingTaggedFileAttachments, initialStartLocation: session.pendingInitialStartLocation
        )
    }

    private func w25InstallPendingUserTurnState(_ state: W25PendingTurnState, on session: AgentTabSession) {
        assert(session.selectedWorkflow == nil && session.pendingFileAttachments.isEmpty && session.pendingTaggedFileAttachments.isEmpty)
        session.selectedWorkflow = state.workflow
        session.pendingFileAttachments = state.attachments
        session.pendingTaggedFileAttachments = state.taggedFileAttachments
        session.pendingInitialStartLocation = state.initialStartLocation
    }

    private func w25ClearPendingUserTurnState(on session: AgentTabSession) {
        session.selectedWorkflow = nil
        session.pendingFileAttachments.removeAll()
        session.pendingTaggedFileAttachments.removeAll()
        session.pendingInitialStartLocation = .local
    }

    private func w25PrepareFirstSendLocation(
        _ location: AgentInitialStartLocation, for session: AgentTabSession,
        ui: W25FirstSendExecutionBridge, validating: @escaping () -> Bool
    ) async throws {
        let hasResources = await ui.hasWorkspaceResources()
        let name = await ui.sessionName(session.tabID)
        try await w25PrepareInitialExecutionLocation(
            location, for: session, hasWorkspaceResources: hasResources,
            validating: validating, admit: ui.admitWorktree, sessionName: { _ in name }
        )
    }

    private func w25DiscardFirstSend(_ tabID: UUID, claim: AgentSessionComposerSubmitClaim, ui: W25FirstSendExecutionBridge) async {
        let info = await ui.discardInfo(tabID)
        guard info.current else { return }
        await w25DiscardFreshFirstSendDestinationIfPossible(
            tabID, claim: claim, isPinned: info.pinned,
            wasPresented: info.wasPresented, hasCarrier: info.hasCarrier,
            closeCarrier: { await ui.closeCarrier(tabID, $0) },
            removeUncarriedSession: { await ui.removeUncarriedSession(tabID) }, focusSource: ui.focusSource
        )
    }

    @discardableResult
    func w25SubmitUserTurnCreatingSessionIfNeeded(
        text: String,
        target: AgentComposerSubmitTarget,
        draftOrigin: AgentComposerSubmitAttempt.DraftOrigin = .session,
        peerInput: (any AgentPeerComposerInput)? = nil,
        createOverride: (@Sendable () async -> UUID?)? = nil,
        ui: W25FirstSendExecutionBridge, bridge: W25UserTurnBridge, local: W25LocalComposerBridge
    ) async -> W25TurnSubmissionResult {
        let attempt = AgentComposerSubmitAttempt(
            id: peerInput?.id ?? UUID(),
            target: target,
            inputRevision: 0,
            noticeRevision: 0,
            rawDraftSnapshot: text, draftOrigin: draftOrigin
        )
        switch await ui.claim(attempt) {
        case let .claimed(claim):
            if draftOrigin == .peerWindow {
                claim.retainPeerInput(peerInput)
            }
            let result = await w25ExecuteComposerSubmitAttempt(
                text: text,
                claim: claim,
                createOverride: createOverride, ui: ui, bridge: bridge, local: local
            )
            if result == .submitted { claim.scope.submissions.endCopyWithoutRow(claim) }
            return result
        case .rejected:
            return .blocked(message: bridge.prepared.staleMessage)
        }
    }

    @discardableResult
    func w25ExecuteComposerSubmitAttempt(
        text: String,
        claim: AgentSessionComposerSubmitClaim,
        createOverride: (@Sendable () async -> UUID?)? = nil,
        ui: W25FirstSendExecutionBridge, bridge: W25UserTurnBridge, local: W25LocalComposerBridge
    ) async -> W25TurnSubmissionResult {
        let target = claim.attempt.target
        let claimedSourceSession = claim.sourceSession
        // Even a late, already-withdrawn executor must acknowledge its original producer.
        defer { _ = claim.scope.submissions.release(claim) }
        guard !Task.isCancelled, claim.cancellation.beginExecution(), claim.scope.submissions.isCurrent(claim) else {
            return .blocked(message: bridge.prepared.staleMessage)
        }

        switch target.route {
        case .existingAgentSession:
            // A canonical command already proved that its writer is restored. Going back
            // through the active window here could adopt a successor or refuse on detach.
            let preparedIdentity: ObjectIdentifier? = if claim.canonicalHost != nil {
                ObjectIdentifier(claimedSourceSession)
            } else {
                await ui.ensureReady(target.tabID)
            }
            let preparedSession = claimedSourceSession
            guard !Task.isCancelled, preparedIdentity == ObjectIdentifier(preparedSession), scope.sessions[target.tabID] === preparedSession,
                  claim.ownsInput(to: preparedSession)
            else {
                return .blocked(message: bridge.prepared.staleMessage)
            }
            // Recorded once the session is restored, so restoring it is not taken for a change.
            claim.captureModelSelection(w25ComposerModelSelection(of: preparedSession, claim: claim))
            if let host = claim.canonicalHost {
                do {
                    try await host.requireComposerWorkspace(claim)
                } catch {
                    if claim.cancellation.isWithdrawn { return .blocked(message: "") }
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? bridge.prepared.staleMessage)
                }
            }
            guard !Task.isCancelled, scope.sessions[target.tabID] === preparedSession, claim.ownsInput(to: preparedSession) else {
                return .blocked(message: bridge.prepared.staleMessage)
            }
            if let message = preparedSession.operationAdmissionFailureMessage {
                return .blocked(message: message)
            }
            if claim.canonicalHost == nil, let rejectionReason = await ui.rejectionReason(target, ObjectIdentifier(preparedSession)) {
                await ui.reject(target, rejectionReason)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            let pendingState = w25PendingUserTurnState(from: preparedSession)
            guard let initialLocation = target.expectedInitialStartLocation,
                  initialLocation != .local,
                  pendingState.initialStartLocation == initialLocation
            else {
                let result = await w25SubmitClaimedComposerUserTurn(
                    text: text,
                    claim: claim,
                    session: preparedSession,
                    destinationTabID: target.tabID, bridge: bridge, local: local
                )
                if result == .submitted {
                    claim.scope.submissions.clearSubmittedDraft(claim)
                }
                return result
            }
            let sourceSnapshot = w25FirstSendSourceSnapshot(session: preparedSession)
            claim.cancellation.ownsInitialPreparation(on: preparedSession)
            AgentSessionComposerSubmitRuntime.beginInitialWorktreePreparation(for: preparedSession)
            await ui.syncComposer(target.tabID, true, false)
            defer {
                AgentSessionComposerSubmitRuntime.endInitialWorktreePreparation(for: preparedSession)
                Task { await ui.syncComposer(target.tabID, true, true) }
            }
            if let blocked = w25PreflightInitialUserTurn(text: text, session: preparedSession, draftOrigin: claim.attempt.draftOrigin, bridge: bridge) {
                return blocked
            }
            do {
                try await w25PrepareFirstSendLocation(initialLocation, for: preparedSession, ui: ui) {
                    !Task.isCancelled
                        && self.scope.submissions.isCurrent(claim)
                        && self.scope.sessions[target.tabID] === preparedSession
                        && preparedSession.activeAgentSessionID == target.expectedSourceAgentSessionID
                        && self.w25FirstSendSourceMatches(sourceSnapshot, tabID: target.tabID)
                        && self.w25PendingUserTurnState(from: preparedSession) == pendingState
                }
            } catch {
                return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            guard preparedSession.activeAgentSessionID
                == target.expectedSourceAgentSessionID
            else {
                await ui.reject(target, "agent_session_id_mismatch")
                return .blocked(message: bridge.prepared.staleMessage)
            }
            guard !Task.isCancelled,
                  scope.submissions.isCurrent(claim),
                  scope.sessions[target.tabID] === preparedSession,
                  w25FirstSendSourceMatches(sourceSnapshot, tabID: target.tabID),
                  w25PendingUserTurnState(from: preparedSession) == pendingState
            else {
                return .blocked(message: bridge.prepared.staleMessage)
            }
            if let blocked = w25PreflightInitialUserTurn(text: text, session: preparedSession, draftOrigin: claim.attempt.draftOrigin, bridge: bridge) {
                return blocked
            }
            AgentSessionComposerSubmitRuntime.consumeInitialStartLocation(for: preparedSession)
            await ui.applyBindings(target.tabID, ObjectIdentifier(preparedSession))
            let result = await w25SubmitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: preparedSession,
                destinationTabID: target.tabID, bridge: bridge, local: local
            )
            if result == .submitted {
                claim.scope.submissions.clearSubmittedDraft(claim)
            }
            return result
        case .createAgentSessionFromSourceTab:
            let sourceSession = claimedSourceSession
            claim.captureModelSelection(w25ComposerModelSelection(of: sourceSession, claim: claim))
            if createOverride == nil, let draft = claim.foregroundDraftCarrier, let host = claim.canonicalHost {
                let result = await w25SendFromForegroundDraft(text, claim: claim, host: host, draft: draft, bridge: bridge, local: local)
                if result == .submitted {
                    claim.scope.submissions.clearSubmittedDraft(claim)
                }
                return result
            }
            let sourceSnapshot = w25FirstSendSourceSnapshot(session: sourceSession)
            let pendingState = w25PendingUserTurnState(from: sourceSession)
            let preparesExecutionLocation = pendingState.initialStartLocation != .local
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: sourceSession)
                AgentSessionComposerSubmitRuntime.beginInitialWorktreePreparation(for: sourceSession)
                await ui.syncComposer(target.tabID, true, false)
            }
            defer {
                if preparesExecutionLocation {
                    AgentSessionComposerSubmitRuntime.endInitialWorktreePreparation(for: sourceSession)
                    Task { await ui.syncComposer(target.tabID, true, true) }
                }
            }
            let newTabID = if let createOverride {
                await createOverride()
            } else {
                await ui.createTab(claim)
            }
            guard let destinationTabID = newTabID else {
                return .blocked(message: "Failed to create a new agent session.")
            }
            guard !Task.isCancelled,
                  scope.submissions.isCurrent(claim)
            else {
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            guard scope.sessions[target.tabID] === sourceSession else {
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            if let rejectionReason = await ui.rejectionReason(target, ObjectIdentifier(sourceSession)) {
                await ui.reject(target, rejectionReason)
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            guard scope.submissions.isCurrent(claim),
                  w25FirstSendSourceMatches(sourceSnapshot, tabID: target.tabID)
            else {
                await ui.reject(target, "source_pending_state_changed")
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            guard destinationTabID != target.tabID else {
                await ui.reject(target, "invalid_first_send_destination")
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: "Failed to create a new agent session.")
            }
            guard let destinationIdentity = await ui.materialize(destinationTabID),
                  let destinationSession = scope.sessions[destinationTabID], ObjectIdentifier(destinationSession) == destinationIdentity
            else { return .blocked(message: bridge.prepared.staleMessage) }
            guard w25IsFreshFirstSendDestination(destinationSession),
                  claim.cancellation.destination === destinationSession || scope.submissions.alias(claim, to: destinationSession)
            else {
                await ui.reject(target, "invalid_first_send_destination")
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: "Failed to create a new agent session.")
            }
            await ui.movePending(claim.attempt.id, destinationTabID)
            if preparesExecutionLocation {
                claim.cancellation.ownsInitialPreparation(on: destinationSession)
                AgentSessionComposerSubmitRuntime.beginInitialWorktreePreparation(for: destinationSession)
                await ui.syncComposer(destinationTabID, false, false)
            }
            defer {
                if preparesExecutionLocation {
                    AgentSessionComposerSubmitRuntime.endInitialWorktreePreparation(for: destinationSession)
                    Task { await ui.syncComposer(destinationTabID, false, true) }
                }
            }
            let destinationBinding = destinationSession.persistentSessionBindingIdentity
            w25ApplyFirstSendSettings(sourceSnapshot, to: destinationSession)
            if !pendingState.isEmpty {
                w25InstallPendingUserTurnState(pendingState, on: destinationSession)
            }
            if let blocked = w25PreflightInitialUserTurn(text: text, session: destinationSession, draftOrigin: .session, bridge: bridge) {
                w25ClearPendingUserTurnState(on: destinationSession)
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return blocked
            }
            if preparesExecutionLocation {
                do {
                    try await w25PrepareFirstSendLocation(pendingState.initialStartLocation, for: destinationSession, ui: ui) {
                        !Task.isCancelled
                            && self.scope.submissions.isCurrent(claim)
                            && self.scope.sessions[destinationTabID] === destinationSession
                            && destinationSession.persistentSessionBindingIdentity == destinationBinding
                            && self.scope.sessions[target.tabID] === sourceSession
                            && self.w25FirstSendSourceMatches(sourceSnapshot, tabID: target.tabID)
                            && self.w25PendingUserTurnState(from: destinationSession) == pendingState
                    }
                } catch {
                    if scope.sessions[destinationTabID] === destinationSession,
                       destinationSession.persistentSessionBindingIdentity == destinationBinding
                    {
                        w25ClearPendingUserTurnState(on: destinationSession)
                    }
                    await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                    return .blocked(message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            guard !Task.isCancelled,
                  scope.submissions.isCurrent(claim),
                  scope.sessions[destinationTabID] === destinationSession,
                  destinationSession.persistentSessionBindingIdentity == destinationBinding,
                  scope.sessions[target.tabID] === sourceSession,
                  w25FirstSendSourceMatches(sourceSnapshot, tabID: target.tabID),
                  w25PendingUserTurnState(from: destinationSession) == pendingState
            else {
                if scope.sessions[destinationTabID] === destinationSession,
                   destinationSession.persistentSessionBindingIdentity == destinationBinding
                {
                    w25ClearPendingUserTurnState(on: destinationSession)
                }
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return .blocked(message: bridge.prepared.staleMessage)
            }
            if let blocked = w25PreflightInitialUserTurn(text: text, session: destinationSession, draftOrigin: .session, bridge: bridge) {
                w25ClearPendingUserTurnState(on: destinationSession)
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return blocked
            }
            AgentSessionComposerSubmitRuntime.consumeInitialStartLocation(for: destinationSession)
            await ui.applyBindings(destinationTabID, ObjectIdentifier(destinationSession))
            let result = await w25SubmitClaimedComposerUserTurn(
                text: text,
                claim: claim,
                session: destinationSession,
                destinationTabID: destinationTabID, bridge: bridge, local: local
            )
            guard result == .submitted else {
                if scope.sessions[destinationTabID] === destinationSession,
                   destinationSession.persistentSessionBindingIdentity == destinationBinding
                {
                    w25ClearPendingUserTurnState(on: destinationSession)
                }
                await w25DiscardFirstSend(destinationTabID, claim: claim, ui: ui)
                return result
            }
            guard !Task.isCancelled, scope.sessions[destinationTabID] === destinationSession,
                  destinationSession.persistentSessionBindingIdentity == destinationBinding,
                  claim.ownsInput(to: destinationSession) else { return result }
            w25ClearPendingUserTurnState(on: sourceSession)
            claim.scope.submissions.clearSubmittedDraft(claim)
            return result
        }
    }
}
