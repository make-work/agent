import Combine
import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS

/// Wave 2.5 host boundary for `AgentModeViewModel+RunLifecycleAndMCPTools`.
///
/// Annotated `@MainActor` today so W4 flips this file alongside `AgentSessionRuntimeHost`
/// to `@AgentSessionActor`.
extension AgentSessionRuntimeHost {
    // MARK: - Run Lifecycle & MCP Tools

    enum W25CanonicalStartResult {
        case canonical(CodexAgentModeCoordinator.NativeSendOutcome?)
        case nonCanonical
    }

    func w25_recordStartFailure(
        outcome: AgentRunStartOutcomeRecorder?,
        message: String
    ) async {
        outcome?.recordStartFailure(message: message)
    }

    func w25_startCanonicalAgentRunIfActive(
        tabID: UUID,
        initialMessage: String,
        attachments: [AgentFileAttachment],
        taggedFileAttachments: [AgentTaggedFileAttachment],
        codexFallbackContext: AgentTabSession.CodexFallbackSubmissionContext?,
        directStartOptions: AgentDirectRunStartOptions,
        startOutcome: AgentRunStartOutcomeRecorder?,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation?,
        staleMessage: String
    ) async -> W25CanonicalStartResult {
        guard let activation = workspaceActivation else { return .nonCanonical }
        guard let session = scope.sessions[tabID],
              let command = try? scope.admit(session: session, expectedWorkspaceID: activation.key.owner.workspaceID)
        else {
            startOutcome?.recordStartFailure(message: staleMessage)
            return .canonical(.preDispatchRejected(message: staleMessage))
        }
        let outcome = await startCanonicalRequest(
            command: command,
            message: initialMessage,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            codexFallbackContext: codexFallbackContext,
            options: directStartOptions,
            outcome: startOutcome,
            providerSwitchPreparation: providerSwitchPreparation
        )
        return .canonical(outcome)
    }

    /// Shared `@AgentSessionActor` startup environment for non-canonical / legacy window runs
    /// and queued follow-up continuations (including ACP steering rollover and Claude follow-ups).
    func w25_makeLegacyStartEnvironment(
        providerInput: AgentSessionProviderInputRuntime
    ) -> AgentSessionRunStartRuntime.Environment? {
        guard let execution = scope.execution else { return nil }
        let aux = w25Aux
        return AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: { [weak aux] in aux?.workspaceInputs.activeWorkspaceID },
            prepareSession: { _ in },
            availabilityFailure: { [weak aux] agent in
                if let message = agent.switchedOffMessage { return message }
                guard let availability = aux?.workspaceInputs.liveAgentAvailability else { return nil }
                return AgentModelCatalog.isAgentAvailable(agent, availability: availability)
                    ? nil : "\(agent.displayName) is unavailable."
            },
            bindSession: { session in
                session.activeAgentSessionID.map { .init(sessionID: $0, creation: nil) }
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: providerInput,
            workspacePaths: { [weak aux] in aux?.workspaceInputs.workspacePaths ?? [] },
            inputWorkspace: { [weak self, weak aux] session in
                guard let self, let store = aux?.workspaceInputs.workspaceFileContextStore else { return nil }
                return .init(store: store, lookupSource: w25_workspaceLookupContextSource(for: session))
            },
            initialThreadInput: { [weak self] session in
                await self?.w25_captureLegacyInitialThreadInput(for: session)
            },
            composition: { [weak self, weak aux] in
                let fallback = aux?.workspaceInputs.fallbackWorkspacePath
                let resources = self?.providerResources ?? .init(
                    headless: { agent, modelString in
                        AgentRunProviderComposition.makeHeadlessProvider(agent: agent, modelString: modelString)
                    },
                    acp: { agent, modelString in
                        try await ACPAgentProviderFactory.makeProvider(for: agent, modelString: modelString)
                    },
                    controller: { provider, runRequest in
                        try ACPAgentSessionController(provider: provider, runRequest: runRequest)
                    }
                )
                return AgentModeRunComposition(
                    execution: execution,
                    resources: resources,
                    workspace: .init(fallbackWorkspacePath: fallback)
                )
            },
            captureVisualProviderLaunchInput: { [weak self, weak aux] command in
                guard let self else {
                    throw AgentHostWorkspaceResources.Failure.authorityUnavailable
                }
                let onCapture = aux?.presentationCallbacks?.onCaptureVisualWorkspace
                return try await w25_captureVisualProviderLaunchInput(
                    for: command,
                    captureWorkspace: { workspaceID in
                        guard let onCapture else { return nil }
                        return await onCapture(workspaceID)
                    }
                )
            }
        )
    }

    /// Follow-up continuation launcher for non-canonical windows (when `workspaceActivation == nil`).
    func w25_makeLegacyFollowUpLaunch() -> AgentSessionRunContinuationRuntime.Launch? {
        guard let links = scope.linkExecution,
              let environment = w25_makeLegacyStartEnvironment(providerInput: links.commands.input)
        else { return nil }
        return .init { [weak self] session, instruction, outcome in
            guard let self,
                  scope.sessions[session.tabID] === session,
                  let links = scope.linkExecution
            else { return }
            if let sessionID = session.activeAgentSessionID,
               AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
               || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
            {
                return
            }
            _ = await scope.startup.start(
                session: session,
                initialMessage: instruction.providerText,
                attachments: instruction.followUpAttachments,
                taggedFileAttachments: instruction.followUpTags,
                directStartOptions: instruction.followUpOptions,
                startOutcome: outcome,
                claudeCoordinator: claudeCoordinator,
                links: links,
                environment: environment
            )
        }
    }

    #if DEBUG
        func w25_startDebugAgentRun(
            tabID: UUID,
            initialMessage: String,
            attachments: [AgentFileAttachment],
            taggedFileAttachments: [AgentTaggedFileAttachment],
            codexFallbackContext: AgentTabSession.CodexFallbackSubmissionContext?,
            appliedWorkflow: AgentWorkflowDefinition?,
            directStartOptions: AgentDirectRunStartOptions,
            startOutcome: AgentRunStartOutcomeRecorder?,
            providerSwitchPreparation: AgentProviderSwitchSendPreparation?,
            environment: AgentSessionRunStartRuntime.Environment
        ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
            guard let session = scope.sessions[tabID],
                  let links = scope.linkExecution
            else { return nil }
            if let sessionID = session.activeAgentSessionID,
               AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
               || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
            {
                return nil
            }
            return await scope.startup.start(
                session: session,
                initialMessage: initialMessage,
                attachments: attachments,
                taggedFileAttachments: taggedFileAttachments,
                codexFallbackContext: codexFallbackContext,
                appliedWorkflow: appliedWorkflow,
                directStartOptions: directStartOptions,
                startOutcome: startOutcome,
                providerSwitchPreparation: providerSwitchPreparation,
                claudeCoordinator: claudeCoordinator,
                links: links,
                environment: environment
            )
        }

        func w25_startDebugLinkCommandRun(
            tabID: UUID,
            text: String,
            attachments: [AgentFileAttachment],
            options: AgentDirectRunStartOptions,
            outcome: AgentRunStartOutcomeRecorder?,
            preparation: AgentProviderSwitchSendPreparation?,
            providerInput: AgentSessionProviderInputRuntime
        ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
            guard var startEnvironment = w25_makeLegacyStartEnvironment(providerInput: providerInput) else { return nil }
            startEnvironment.test_startOverride = { [weak self] session, augmented, original in
                guard let override = self?.w25SnapshotCache.withLock({ $0.testProviderSwitchStart }) else { return false }
                await override(session, augmented, original)
                return true
            }
            return await w25_startDebugAgentRun(
                tabID: tabID,
                initialMessage: text,
                attachments: attachments,
                taggedFileAttachments: [],
                codexFallbackContext: nil,
                appliedWorkflow: nil,
                directStartOptions: options,
                startOutcome: outcome,
                providerSwitchPreparation: preparation,
                environment: startEnvironment
            )
        }
    #endif

    func w25_workspaceLookupContextSource(
        for session: AgentTabSession
    ) -> AgentWorkspaceLookupContextSource? {
        session.worktreeBindingTransitionInProgress ? nil : .init(
            activeAgentSessionID: session.activeAgentSessionID,
            worktreeBindings: session.worktreeBindings
        )
    }

    struct W25VisualWorkspaceSnapshot {
        let fallbackWorkspacePath: String?
        let isCurrent: @Sendable () -> Bool
    }

    func w25_captureVisualProviderLaunchInput(
        for command: AgentSessionRuntimeStore.Command,
        captureWorkspace: @MainActor (UUID) async -> W25VisualWorkspaceSnapshot?
    ) async throws -> AgentProviderLaunchInput {
        try command.requireCurrent()
        let session = command.writer.session
        let workspaceID = command.identity.workspaceID
        guard !session.worktreeBindingTransitionInProgress,
              let snapshot = await captureWorkspace(workspaceID)
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        try command.requireCurrent()
        guard !session.worktreeBindingTransitionInProgress else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let bindings = session.worktreeBindings
        return try .init(
            origin: command,
            workspace: .init(fallbackWorkspacePath: snapshot.fallbackWorkspacePath),
            bindings: bindings,
            resourcesAreCurrent: { [weak session] in
                guard let session else { return false }
                return snapshot.isCurrent()
                    && !session.worktreeBindingTransitionInProgress
                    && session.worktreeBindings == bindings
            }
        )
    }

    struct W25RunStartEnvironmentCallbacks {
        let currentWorkspaceID: @AgentSessionActor () -> UUID?
        let prepareSession: @MainActor @Sendable (UUID, AgentTabSession) async -> Void
        let availabilityFailure: @Sendable (AgentProviderKind) -> String?
        let bindSession: @MainActor @Sendable (AgentTabSession) async -> AgentSessionRunStartRuntime.BindingAdmission?
        let workspacePaths: @Sendable () -> [String]
        let inputWorkspace: @MainActor @Sendable (AgentTabSession) async throws -> AgentSessionProviderInputRuntime.WorkspaceSource?
        let initialThreadInput: @MainActor @Sendable (UUID, AgentTabSession) async throws -> AgentSessionProviderInputRuntime.InitialThreadInput?
        let composition: @AgentSessionActor () -> AgentModeRunComposition
        let captureVisualWorkspace: @MainActor @Sendable (UUID) async -> W25VisualWorkspaceSnapshot?
        let testStartOverride: (@MainActor @Sendable (AgentTabSession, String, String) async -> Bool)?
    }

    func w25_makeRunStartEnvironment(
        providerInput: AgentSessionProviderInputRuntime,
        callbacks: W25RunStartEnvironmentCallbacks
    ) -> AgentSessionRunStartRuntime.Environment {
        var environment = AgentSessionRunStartRuntime.Environment(
            currentWorkspaceID: callbacks.currentWorkspaceID,
            prepareSession: { session in
                await callbacks.prepareSession(session.tabID, session)
            },
            availabilityFailure: callbacks.availabilityFailure,
            bindSession: { session in
                await callbacks.bindSession(session)
            },
            providerSwitchRefusal: { AgentSessionLinkExecutionRuntime.providerSwitchStartRefusal($0).message },
            input: providerInput,
            workspacePaths: callbacks.workspacePaths,
            inputWorkspace: { session in
                try await callbacks.inputWorkspace(session)
            },
            initialThreadInput: { session in
                try await callbacks.initialThreadInput(session.tabID, session)
            },
            composition: callbacks.composition,
            captureVisualProviderLaunchInput: { [weak self] command in
                guard let self else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
                return try await w25_captureVisualProviderLaunchInput(
                    for: command,
                    captureWorkspace: callbacks.captureVisualWorkspace
                )
            },
            workspaceCaptureOrder: .afterSkillExpansion
        )
        #if DEBUG
            environment.test_startOverride = callbacks.testStartOverride.map { override in
                { session, message, display in
                    await override(session, message, display)
                }
            }
        #endif
        return environment
    }

    func w25_makeRunCancelTarget(
        tabID: UUID,
        session: AgentTabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt?
    ) -> AgentRunCancelTarget {
        AgentRunCancelTarget.capture(
            tabID: tabID,
            session: session,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt
        )
    }

    func w25_retireTimedOutManagedStopIfEligible(for session: AgentTabSession) -> UUID? {
        guard AgentSessionRunStartRuntime.retireTimedOutManagedStop(for: session) else { return nil }
        return session.tabID
    }

    func w25_cancelAgentRun(
        tabID: UUID,
        completion: AgentModeRunService.CancellationCompletion,
        origin: AgentModeRunService.CancellationOrigin,
        approvalStore: ApplyEditsApprovalStore,
        ensureRunService: @escaping @MainActor @Sendable () async -> Void,
        onRetiredManagedStop: @escaping @MainActor @Sendable (UUID) async -> Void
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        if scope.execution == nil {
            await ensureRunService()
        }
        guard let execution = scope.execution else { return }
        let interactions = w25_interactions(approvalStore: approvalStore)
        if origin == .explicitStop, let start = AgentSessionRunStartRuntime.withdrawPendingComposerStart(
            for: session,
            prepareStop: {
                if let links = scope.linkExecution {
                    _ = interactions.prepareRunCancellation(
                        session: session,
                        intent: .userStop,
                        origin: origin,
                        links: links
                    )
                }
            },
            execution: { execution }
        ) {
            if completion == .terminalTeardownCompleted { _ = await start.awaitFinalization() }
            _ = await interactions.awaitOracleBackgroundDrain(for: session)
            return
        }
        if AgentSessionRunStartRuntime.retireTimedOutManagedStop(for: session) {
            await onRetiredManagedStop(tabID)
        }
        await execution.cancelRun(tabID: tabID, session: session, completion: completion, origin: origin)
    }

    struct W25CancelTargetRejectionSnapshot {
        let reason: String
        let liveRunID: UUID?
        let liveAgentSessionID: UUID?
        let liveRunAttemptID: UUID?
        let livePendingInputRequestID: String?
        let liveRunStateRaw: String
    }

    enum W25CancelTargetOutcome {
        case cancelled
        case rejectedPendingStop
        case rejected(W25CancelTargetRejectionSnapshot)
    }

    func w25_cancelAgentRun(
        target: AgentRunCancelTarget,
        completion: AgentModeRunService.CancellationCompletion,
        approvalStore: ApplyEditsApprovalStore,
        ensureRunService: @escaping @MainActor @Sendable () async -> Void,
        onRetiredManagedStop: @escaping @MainActor @Sendable (UUID) async -> Void
    ) async -> W25CancelTargetOutcome {
        guard let session = scope.sessions[target.tabID] else {
            return .rejected(W25CancelTargetRejectionSnapshot(
                reason: "missing_session",
                liveRunID: nil,
                liveAgentSessionID: nil,
                liveRunAttemptID: nil,
                livePendingInputRequestID: nil,
                liveRunStateRaw: "missing"
            ))
        }
        if let attemptID = target.expectedPendingComposerAttemptID {
            guard AgentSessionRunStartRuntime.matchesPendingComposerStop(target, attemptID: attemptID, session: session) else {
                return .rejectedPendingStop
            }
            await w25_cancelAgentRun(
                tabID: target.tabID,
                completion: completion,
                origin: .explicitStop,
                approvalStore: approvalStore,
                ensureRunService: ensureRunService,
                onRetiredManagedStop: onRetiredManagedStop
            )
            return .cancelled
        }
        if AgentSessionRunStartRuntime.retireTimedOutManagedStop(for: session) {
            await onRetiredManagedStop(target.tabID)
        }
        let interactions = w25_interactions(approvalStore: approvalStore)
        if !session.runState.isActive,
           target.expectedActiveAgentSessionID == session.activeAgentSessionID,
           let revision = session.lastTerminalCommitRevision,
           revision.expectedRunID == target.expectedRunID,
           revision.ownership.attemptID == target.expectedRunAttemptID,
           let owner = session.oracleBackgroundOwner,
           OracleBackgroundInvocationRegistry.shared.hasLiveOwner(owner)
        {
            if let links = scope.linkExecution {
                _ = interactions.prepareRunCancellation(
                    session: session,
                    intent: .userStop,
                    origin: .explicitStop,
                    links: links
                )
            }
            _ = await interactions.awaitOracleBackgroundDrain(for: session)
            return .cancelled
        }
        if let reason = w25_cancelTargetRejectionReason(target, session: session) {
            return .rejected(W25CancelTargetRejectionSnapshot(
                reason: reason,
                liveRunID: session.runID,
                liveAgentSessionID: session.activeAgentSessionID,
                liveRunAttemptID: session.activeRunAttemptID,
                livePendingInputRequestID: session.pendingUserInputRequest?.receipt.requestID.displayValue,
                liveRunStateRaw: session.runState.rawValue
            ))
        }
        if scope.execution == nil {
            await ensureRunService()
        }
        if let execution = scope.execution {
            await execution.cancelRun(
                tabID: target.tabID,
                session: session,
                completion: completion,
                origin: .explicitStop
            )
        }
        return .cancelled
    }

    private func w25_cancelTargetRejectionReason(
        _ target: AgentRunCancelTarget,
        session: AgentTabSession
    ) -> String? {
        guard session.runState.isActive else { return "inactive_run" }
        guard let expectedRunID = target.expectedRunID else { return "missing_expected_run_id" }
        if session.runID != expectedRunID { return "run_id_mismatch" }
        if session.activeAgentSessionID != target.expectedActiveAgentSessionID { return "agent_session_id_mismatch" }
        if session.activeRunAttemptID != target.expectedRunAttemptID { return "run_attempt_id_mismatch" }
        if let expectedPendingUserInputReceipt = target.expectedPendingUserInputReceipt,
           session.pendingUserInputRequest?.receipt != expectedPendingUserInputReceipt
        {
            return "pending_user_input_request_mismatch"
        }
        return nil
    }

    struct W25SubmitTargetSessionSnapshot {
        let sessionObjectID: ObjectIdentifier
        let runState: AgentSessionRunState
        let runID: UUID?
        let activeRunAttemptID: UUID?
        let restorationAdmissionFailureMessage: String?
        let composerSubmissionToken: UUID
        let activeComposerSubmitAttemptID: UUID?
        let persistentBindingSessionID: UUID?
        let persistentBindingGeneration: UUID?
        let bindingTransitionGeneration: UInt64
        let bindingTransitionInProgress: Bool
        let isUnsentForegroundComposer: Bool
    }

    struct W25SubmitClaimAcceptedSnapshot {
        let attemptID: UUID
        let sourceTabID: UUID
        let sourceTabSessionIdentityDescription: String
        let capturedSubmissionToken: UUID
        let liveSubmissionToken: UUID
        let inputRevision: UInt64
        let persistentBindingSessionID: UUID?
        let persistentBindingGeneration: UUID?
        let bindingTransitionGeneration: UInt64
    }

    struct W25SubmitClaimReleaseSnapshot {
        let attemptID: UUID
        let sourceTabID: UUID
        let activeClaimID: UUID?
        let sourceTabSessionIdentityDescription: String
        let liveSourceTabSessionIdentityDescription: String
    }

    private func w25_makeSubmitTargetSessionSnapshot(
        for session: AgentTabSession
    ) -> W25SubmitTargetSessionSnapshot {
        W25SubmitTargetSessionSnapshot(
            sessionObjectID: ObjectIdentifier(session),
            runState: session.runState,
            runID: session.runID,
            activeRunAttemptID: session.activeRunAttemptID,
            restorationAdmissionFailureMessage: session.restorationAdmissionFailureMessage,
            composerSubmissionToken: session.composerSubmissionToken,
            activeComposerSubmitAttemptID: session.activeComposerSubmitAttempt?.id,
            persistentBindingSessionID: session.persistentSessionBindingIdentity?.sessionID,
            persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isUnsentForegroundComposer: session.isUnsentForegroundComposer
        )
    }

    func w25_submitTargetSessionSnapshot(
        for session: AgentTabSession?
    ) -> W25SubmitTargetSessionSnapshot? {
        session.map(w25_makeSubmitTargetSessionSnapshot)
    }

    func w25_claimComposerSubmitAttempt(
        _ attempt: AgentComposerSubmitAttempt,
        presentationRejection: String?,
        foregroundDraftCarrierProvider: @Sendable (UUID, UUID) -> ComposeTabState?,
        awaitsExecutor: Bool,
        allowsPendingStartWithdrawal: Bool
    ) -> (result: AgentSessionComposerSubmitClaimResult, acceptedLog: W25SubmitClaimAcceptedSnapshot?) {
        // Files added or removed just before Return belong to this message.
        w25DrainPendingDraftOps()
        let target = attempt.target
        let source = scope.sessions[target.tabID]
        let foregroundDraftCarrier: ComposeTabState? = if source?.isUnsentForegroundComposer == true,
                                                          target.route == .createAgentSessionFromSourceTab,
                                                          let workspaceID = workspaceActivation?.key.owner.workspaceID
        {
            foregroundDraftCarrierProvider(workspaceID, target.tabID)
        } else {
            nil
        }
        let result = scope.submissions.claim(
            attempt,
            presentationRejection: presentationRejection,
            foregroundDraftCarrier: foregroundDraftCarrier,
            publishesPresentation: false,
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
        switch result {
        case let .claimed(claim):
            scope.presentation.composerClaimChanged(claim.sourceSession)
            let claimAttempt = claim.attempt
            let session = claim.sourceSession
            let log = W25SubmitClaimAcceptedSnapshot(
                attemptID: claimAttempt.id,
                sourceTabID: claimAttempt.sourceTabID,
                sourceTabSessionIdentityDescription: String(describing: claimAttempt.sourceTabSessionIdentity),
                capturedSubmissionToken: claimAttempt.capturedSubmissionToken,
                liveSubmissionToken: session.composerSubmissionToken,
                inputRevision: claimAttempt.inputRevision,
                persistentBindingSessionID: session.persistentSessionBindingIdentity?.sessionID,
                persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
                bindingTransitionGeneration: session.bindingTransitionGeneration
            )
            return (result, log)
        case .rejected:
            return (result, nil)
        }
    }

    func w25_releaseComposerSubmitClaim(
        _ claim: AgentSessionComposerSubmitClaim
    ) -> (released: Bool, releaseLog: W25SubmitClaimReleaseSnapshot) {
        let released = claim.scope.submissions.release(claim)
        let attempt = claim.attempt
        let session = claim.sourceSession
        let log = W25SubmitClaimReleaseSnapshot(
            attemptID: attempt.id,
            sourceTabID: attempt.sourceTabID,
            activeClaimID: session.activeComposerSubmitAttempt?.id,
            sourceTabSessionIdentityDescription: String(describing: attempt.sourceTabSessionIdentity),
            liveSourceTabSessionIdentityDescription: String(describing: ObjectIdentifier(session))
        )
        return (released, log)
    }

    func w25_clearComposerDraftIfUnchanged(for claim: AgentSessionComposerSubmitClaim) {
        claim.scope.submissions.clearSubmittedDraft(claim)
    }

    func w25_oracleToolSettlementCallbacks(
        tabID: UUID,
        sessionID: UUID?,
        runID: UUID?,
        invocationID: UUID,
        toolName: String
    ) -> OracleToolSettlementCallbacks? {
        guard let session = scope.sessions[tabID],
              let sessionID,
              let runID,
              session.activeAgentSessionID == sessionID,
              session.runID == runID,
              let execution = scope.execution
        else { return nil }
        return execution.oracleToolSettlementCallbacks(
            session: session,
            invocationID: invocationID,
            toolName: toolName,
            isOwnerCurrent: { [weak self, weak session] in
                guard let self, let session else { return false }
                return scope.sessions[tabID] === session
            }
        )
    }

    func w25_cancelActiveToolsForRun(runID: UUID, reason: String?) -> Int {
        runToolCanceller(runID, reason)
    }

    func w25_shareThoughts(_ thoughts: String, title: String?, tabID: UUID) -> Bool {
        guard let session = scope.sessions[tabID],
              AgentSessionRunStartRuntime.appendSharedThoughts(thoughts, title: title, to: session)
        else { return false }
        scope.persistence.scheduleSave(for: tabID)
        return true
    }

    func w25_operationAdmissionFailureMessage(tabID: UUID) -> String? {
        scope.sessions[tabID]?.operationAdmissionFailureMessage
    }

    func w25_waitForNextUserInstruction(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        prompt: String?,
        timeoutSeconds: TimeInterval?,
        ensureSessionReady: @escaping @MainActor @Sendable () async -> ObjectIdentifier,
        requireLifecycleTarget: (@MainActor @Sendable () async throws -> Void)?,
        augmentProviderText: @escaping @MainActor @Sendable (String, AgentProviderKind, Bool) async -> String
    ) async throws -> UserInstructionResponse {
        guard let original = scope.sessions[tabID],
              ObjectIdentifier(original) == expectedSessionObjectID,
              let sessionID = original.activeAgentSessionID,
              let writer = try? w25_runtimeWriter(sessionID: sessionID),
              writer.scope === scope,
              writer.session === original,
              let links = scope.linkExecution
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its instruction wait.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let readyObjectID = await ensureSessionReady()
        guard let session = scope.sessions[tabID],
              session === original,
              readyObjectID == expectedSessionObjectID,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try await requireLifecycleTarget?()

        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
        }
        try links.replacePriorInstructionWait(command: command)
        guard command.isCurrent else {
            throw MCPError.invalidParams("The Agent session changed while replacing its wait.")
        }
        let waitID = UUID()

        if let queuedText = AgentSessionRunStartRuntime.dequeueWaitingInstruction(for: session) {
            let inputFence = AgentRunStartStopFence(session: session)
            func rollbackDequeuedInstruction() {
                w25DrainPendingDraftOps()
                guard scope.sessions[tabID] === session,
                      inputFence.binding == session.persistentSessionBindingIdentity
                else { return }
                if inputFence.permitsStart(of: session) {
                    AgentSessionRunStartRuntime.requeueWaitingInstruction(queuedText, for: session)
                } else if let draft = scope.drafts.takeLocalDrafts(queuedText.restorableDrafts, for: session).first {
                    // In this step, while the tab still holds this chat. The message has no other copy.
                    scope.drafts.restore(
                        tabID: tabID, text: draft,
                        message: "Restored local queued instruction after refused preparation", strategy: .prependAlways
                    )
                }
            }
            do {
                let text = await augmentProviderText(
                    queuedText.providerText,
                    session.selectedAgent,
                    queuedText.skipsSlashExpansion
                )
                guard command.isCurrent,
                      scope.sessions[tabID] === session,
                      session.currentRestorationBindingToken == bindingToken,
                      session.operationAdmissionFailureMessage == nil
                else {
                    throw MCPError.invalidParams("The Agent session changed while preparing its queued instruction.")
                }
                let dispatchID = AgentSessionLinkPromptDispatchID.waitingContinuation(waitID: waitID)
                let monitoring = links.agentSessionLinkDecoratedProviderText(text, session: session, dispatchID: dispatchID)
                let proof = await links.agentSessionLinkProveProviderInput(for: session, claim: monitoring.claim)
                guard command.isCurrent else { throw CancellationError() }
                if monitoring.claim?.localInput != nil {
                    guard !Task.isCancelled,
                          scope.sessions[tabID] === session,
                          inputFence.permitsStart(of: session)
                    else { throw CancellationError() }
                    try await requireLifecycleTarget?()
                }
                let released = links.agentSessionLinkHandoffProviderInput(
                    for: session,
                    dispatchID: dispatchID,
                    claim: monitoring.claim,
                    proof: proof,
                    isInstructionResult: true
                )
                guard !released.mustAbortDispatch else { throw CancellationError() }
                let response = UserInstructionResponse(text: released.text(text), timedOut: false, elapsedSeconds: 0)
                links.acceptAgentSessionLinkPromptClaim(released.claim)
                return response
            } catch {
                rollbackDequeuedInstruction()
                throw error
            }
        }

        return try await links.waitForInstruction(
            command: command,
            waitID: waitID,
            prompt: prompt,
            timeoutSeconds: timeoutSeconds
        )
    }

    func w25_canPresentAskUserInteraction(tabID: UUID) -> Bool {
        guard let session = scope.sessions[tabID],
              let sessionID = session.activeAgentSessionID,
              let writer = try? w25_runtimeWriter(sessionID: sessionID)
        else { return false }
        return writer.scope === scope && writer.session === session && !scope.isRetiring
    }

    func w25_askUser(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        interaction: AgentAskUserInteraction,
        approvalStore: ApplyEditsApprovalStore,
        ensureSessionReady: @escaping @MainActor @Sendable () async -> ObjectIdentifier,
        requireLifecycleTarget: (@MainActor @Sendable () async throws -> Void)?,
        preparePresentation: (@MainActor (AgentSessionRuntimeStore.Command) async throws -> Void)?
    ) async throws -> AgentAskUserResponse {
        try Task.checkCancellation()
        guard let original = scope.sessions[tabID],
              ObjectIdentifier(original) == expectedSessionObjectID,
              let sessionID = original.activeAgentSessionID,
              let writer = try? w25_runtimeWriter(sessionID: sessionID),
              writer.scope === scope,
              writer.session === original
        else {
            throw MCPError.invalidParams("The Agent session is unavailable for its question.")
        }
        let bindingToken = original.currentRestorationBindingToken
        let readyObjectID = await ensureSessionReady()
        try Task.checkCancellation()
        guard let session = scope.sessions[tabID],
              session === original,
              readyObjectID == expectedSessionObjectID,
              session.currentRestorationBindingToken == bindingToken
        else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try await requireLifecycleTarget?()
        guard case let .success(command) = writer.admitCommand() else {
            throw MCPError.invalidParams("The Agent session changed while preparing its question.")
        }
        if let preparePresentation {
            try await preparePresentation(command)
            try Task.checkCancellation()
            try await requireLifecycleTarget?()
        }
        let interactions = w25_interactions(approvalStore: approvalStore)
        return try await interactions.askUser(command: command, interaction: interaction)
    }

    #if DEBUG
        func w25_test_settleRejectedACPSteeringSubmission(
            id: UUID,
            session: AgentTabSession,
            stopFence: AgentRunStartStopFence
        ) {
            scope.execution?.settleRejectedACPSteeringSubmission(id: id, session: session, stopFence: stopFence)
        }

        func w25_test_resumeStaleACPFlush(
            session: AgentTabSession,
            runID: UUID,
            runAttemptID: UUID,
            stopFence: AgentRunStartStopFence
        ) {
            scope.execution?.test_resumeStaleACPFlush(
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                stopFence: stopFence
            )
        }

        func w25_test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [AgentTabSession.ACPSteeringInstruction],
            session: AgentTabSession,
            stopFence: AgentRunStartStopFence
        ) {
            scope.execution?.test_requeueDequeuedACPSteeringAfterStop(
                instructions,
                session: session,
                stopFence: stopFence
            )
        }
    #endif

    func w25_sessionTabID(for session: AgentTabSession) -> UUID {
        session.tabID
    }

    @discardableResult
    func w25_prepareAgentRunCancellation(
        session: AgentTabSession,
        intent: DomainAgentRunCancellationIntent,
        origin: AgentModeRunService.CancellationOrigin,
        approvalStore: ApplyEditsApprovalStore
    ) -> (@MainActor () async -> Void)? {
        guard let links = scope.linkExecution else { return nil }
        let interactions = w25_interactions(approvalStore: approvalStore)
        guard let teardown = interactions.prepareRunCancellation(
            session: session,
            intent: intent,
            origin: origin,
            links: links
        ) else { return nil }
        return { @MainActor in
            await teardown()
        }
    }

    func w25_buildInitialThreadMessageIfNeeded(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        initialMessage: String,
        assumeFreshProvider: Bool,
        providerInput: AgentSessionProviderInputRuntime,
        captureInput: @escaping @MainActor () async -> AgentSessionProviderInputRuntime.InitialThreadInput?
    ) async -> String {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return initialMessage }
        return await providerInput.buildInitialThreadMessageIfNeeded(
            session: session,
            initialMessage: initialMessage,
            assumeFreshProvider: assumeFreshProvider,
            input: { await captureInput() },
            isCurrent: { true }
        )
    }

    func w25_latestAssistantPreviewText(for session: AgentTabSession) -> String? {
        AgentTranscriptIO.latestAssistantPreviewText(from: session.transcript)
    }

    func w25_runState(forTabID tabID: UUID) -> AgentSessionRunState {
        scope.sessions[tabID]?.runState ?? .idle
    }

    func w25_pendingAskUser(forTabID tabID: UUID) -> AgentAskUserPendingState? {
        scope.sessions[tabID]?.uiPendingAskUser
    }

    func w25_pendingUserInputRequest(forTabID tabID: UUID) -> AgentRequestUserInputRequest? {
        scope.sessions[tabID]?.uiPendingUserInputRequest
    }

    func w25_pendingApproval(forTabID tabID: UUID) -> AgentApprovalRequest? {
        scope.sessions[tabID]?.uiPendingApproval
    }

    func w25_pendingCodexHookReview(forTabID tabID: UUID) -> AgentCodexHookReviewRequest? {
        scope.sessions[tabID]?.uiPendingCodexHookReview
    }

    func w25_pendingPermissionsRequest(forTabID tabID: UUID) -> AgentPermissionsRequest? {
        scope.sessions[tabID]?.uiPendingPermissionsRequest
    }

    func w25_pendingMCPElicitationRequest(forTabID tabID: UUID) -> AgentMCPElicitationRequest? {
        scope.sessions[tabID]?.uiPendingMCPElicitationRequest
    }

    func w25_pendingApplyEditsReview(forTabID tabID: UUID) -> PendingApplyEditsReview? {
        scope.sessions[tabID]?.uiPendingApplyEditsReview
    }

    func w25_closeOracleBackgroundWindowAdmission(approvalStore: ApplyEditsApprovalStore) {
        scope.interactions(routeID: routeID, approvalStore: approvalStore).closeOracleBackgroundAdmission()
    }

    func w25_joinOracleBackgroundWindowDrain(approvalStore: ApplyEditsApprovalStore) async {
        await scope.interactions(routeID: routeID, approvalStore: approvalStore).joinOracleBackgroundDrain()
    }

    func w25_resolvedHandoffSourceTranscript(
        for session: AgentTabSession,
        upToItemID: UUID?
    ) -> AgentTranscript? {
        scope.handoff.resolvedHandoffSourceTranscript(for: session, upToItemID: upToItemID)
    }

    func w25_saveSessionCore(
        for tabID: UUID,
        creationSave: AgentSessionPersistenceRuntime.SessionCreationSave? = nil
    ) async -> AgentSessionSaveCoreResult {
        await scope.persistence.saveSessionCore(for: tabID, creationSave: creationSave)
    }

    func w25_draftText(forTabID tabID: UUID) -> String {
        scope.drafts.text(for: tabID)
    }

    func w25_handleStreamResult(
        _ result: AIStreamResult,
        session: AgentTabSession,
        runID: UUID,
        runAttemptID: UUID
    ) async {
        await scope.stream.handleStreamResult(
            result,
            session: session,
            runID: runID,
            runAttemptID: runAttemptID
        )
    }
}
