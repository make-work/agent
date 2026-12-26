import Combine
import Foundation
import MCP
import OSLog
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptMCPServer
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

@MainActor
extension AgentModeViewModel {
    // MARK: - Agent Run Lifecycle

    /// Start an agent run for the given tab.
    @discardableResult
    func startAgentRun(
        tabID: UUID,
        initialMessage: String,
        attachments: [AgentFileAttachment] = [],
        taggedFileAttachments: [AgentTaggedFileAttachment] = [],
        codexFallbackContext: TabSession.CodexFallbackSubmissionContext? = nil,
        appliedWorkflow: AgentWorkflowDefinition? = nil,
        directStartOptions: AgentDirectRunStartOptions = .default,
        startOutcome: AgentRunStartOutcomeRecorder? = nil,
        providerSwitchPreparation: AgentProviderSwitchSendPreparation? = nil
    ) async -> CodexAgentModeCoordinator.NativeSendOutcome? {
        let host = runtimeHost
        guard !isAwaitingWorkspaceAdoption else {
            await host.w25_recordStartFailure(
                outcome: startOutcome,
                message: Self.staleComposerSubmitTargetMessage
            )
            return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
        }
        switch await host.w25_startCanonicalAgentRunIfActive(
            tabID: tabID,
            initialMessage: initialMessage,
            attachments: attachments,
            taggedFileAttachments: taggedFileAttachments,
            codexFallbackContext: codexFallbackContext,
            directStartOptions: directStartOptions,
            startOutcome: startOutcome,
            providerSwitchPreparation: providerSwitchPreparation,
            staleMessage: Self.staleComposerSubmitTargetMessage
        ) {
        case let .canonical(outcome):
            return outcome
        case .nonCanonical:
            break
        }
        #if DEBUG
            guard canonicalWorkspaceHostPreparation == nil else {
                await host.w25_recordStartFailure(
                    outcome: startOutcome,
                    message: Self.staleComposerSubmitTargetMessage
                )
                return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
            }
            if directStartOptions.periodicWakeID != nil {
                guard sessions[tabID] != nil else { return nil }
            } else {
                _ = await self.session(for: tabID)
            }
            let environment = await makeRunStartEnvironment()
            return await host.w25_startDebugAgentRun(
                tabID: tabID,
                initialMessage: initialMessage,
                attachments: attachments,
                taggedFileAttachments: taggedFileAttachments,
                codexFallbackContext: codexFallbackContext,
                appliedWorkflow: appliedWorkflow,
                directStartOptions: directStartOptions,
                startOutcome: startOutcome,
                providerSwitchPreparation: providerSwitchPreparation,
                environment: environment
            )
        #else
            await host.w25_recordStartFailure(
                outcome: startOutcome,
                message: Self.staleComposerSubmitTargetMessage
            )
            return .preDispatchRejected(message: Self.staleComposerSubmitTargetMessage)
        #endif
    }

    /// A runtime start supplies the exact bound session. Sidebar selection is not lookup authority.
    /// The environment's workspace fence still protects this mutable host content store.
    func runtimeInputWorkspacePaths() -> [String] {
        guard workspaceManager?.activeWorkspaceID != nil else { return [] }
        return currentWorkspacePaths()
    }

    func runtimeInputWorkspaceSource(session: TabSession) async -> AgentSessionProviderInputRuntime.WorkspaceSource? {
        guard workspaceManager?.activeWorkspaceID != nil,
              let store = promptManager?.workspaceFileContextStore else { return nil }
        return .init(
            store: store,
            lookupSource: await runtimeHost.w25_workspaceLookupContextSource(for: session)
        )
    }

    /// Visual starts borrow the window's existing workspace, not a prepared-host lease.
    /// Freeze its launch path and bindings so an external input cannot follow a later projection.
    func captureVisualWorkspaceSnapshot(
        workspaceID: UUID
    ) -> AgentSessionRuntimeHost.W25VisualWorkspaceSnapshot? {
        guard let manager = workspaceManager, manager.activeWorkspaceID == workspaceID else {
            return nil
        }
        w25_syncPresentationWindowState()
        let fallback = workspacePathProvider()
        let roots = manager.activeWorkspace?.repoPaths
        let contextStoreID = promptManager.map { ObjectIdentifier($0.workspaceFileContextStore) }
        let windowState = w25_presentationWindowState
        return .init(
            fallbackWorkspacePath: fallback,
            isCurrent: {
                windowState.withLock { state in
                    state.activeWorkspaceID == workspaceID
                        && state.activeWorkspaceRepoPaths == roots
                        && state.contextStoreObjectID == contextStoreID
                        && state.fallbackWorkspacePath == fallback
                }
            }
        )
    }

    func makeRunStartEnvironment() async -> AgentSessionRunStartRuntime.Environment {
        w25_syncPresentationWindowState()
        let host = runtimeHost
        let windowState = w25_presentationWindowState
        let availability = agentAvailabilityContext
        let unavailableMessages = Dictionary(uniqueKeysWithValues: AgentProviderKind.allCases.map {
            ($0, unavailableAgentMessage(for: $0))
        })
        let initialWorkspacePaths = runtimeInputWorkspacePaths()
        let fallbackWorkspacePath = workspacePathProvider()
        let store = runtimeSessionStore
        let skillCatalog = skillCatalog
        let perfRecorder = perfRecorder
        let callbacks = AgentSessionRuntimeHost.W25RunStartEnvironmentCallbacks(
            currentWorkspaceID: { [weak host] in
                host?.workspaceActivation?.key.owner.workspaceID ?? windowState.withLock { $0.activeWorkspaceID }
            },
            prepareSession: { [weak self] tabID, session in
                await self?.prepareSessionForRunStart(tabID: tabID, session: session)
            },
            availabilityFailure: { agent in
                if let message = agent.switchedOffMessage { return message }
                return AgentModelCatalog.isAgentAvailable(agent, availability: availability)
                    ? nil : (unavailableMessages[agent] ?? "\(agent.displayName) is unavailable.")
            },
            bindSession: { [weak self] session in
                guard let self else { return nil }
                var creation: AgentSessionCreationHandle?
                guard let id = await ensureSessionBoundToTab(session, onCreated: { creation = $0 }) else { return nil }
                return .init(sessionID: id, creation: creation)
            },
            workspacePaths: { initialWorkspacePaths },
            inputWorkspace: { [weak self] in await self?.runtimeInputWorkspaceSource(session: $0) },
            initialThreadInput: { [weak self] tabID, session in
                guard let self else { return nil }
                return captureInitialThreadInput(
                    tabID: tabID,
                    workspace: await runtimeInputWorkspaceSource(session: session)
                )
            },
            composition: {
                guard let execution = host.scope.execution else {
                    preconditionFailure("Execution service must be installed before run start.")
                }
                return AgentModeRunComposition(
                    execution: execution,
                    resources: host.providerResources,
                    workspace: .init(fallbackWorkspacePath: fallbackWorkspacePath)
                )
            },
            captureVisualWorkspace: { [weak self] in self?.captureVisualWorkspaceSnapshot(workspaceID: $0) },
            testStartOverride: {
                #if DEBUG
                    return { [weak self] session, user, initial in
                        guard let self, let hook = test_providerSwitchStart else { return false }
                        await hook(session, user, initial)
                        return true
                    }
                #else
                    return nil
                #endif
            }()
        )
        let providerInput = await host.w25ProviderInputRuntime {
            store.providerInput(skillCatalog: skillCatalog, perfRecorder: perfRecorder)
        }
        return await host.w25_makeRunStartEnvironment(
            providerInput: providerInput,
            callbacks: callbacks
        )
    }

    #if DEBUG
        func test_handleStreamResult(
            _ result: AIStreamResult,
            session: TabSession,
            runID: UUID,
            runAttemptID: UUID
        ) async {
            await handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
        }

        static func test_claudeReasoningStatusPreview(from rawBuffer: String) -> String? {
            let trimmed = rawBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let normalized = ReasoningTextFormatter.normalize(trimmed)
            let candidateLine = normalized
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last(where: { !$0.isEmpty })
                ?? normalized
            var cleaned = candidateLine
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            while cleaned.hasPrefix("#") {
                cleaned.removeFirst()
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for marker in ["- ", "* ", "• "] where cleaned.hasPrefix(marker) {
                cleaned.removeFirst(marker.count)
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if cleaned.hasPrefix("**"), cleaned.hasSuffix("**"), cleaned.count > 4 {
                cleaned.removeFirst(2)
                cleaned.removeLast(2)
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !cleaned.isEmpty else { return nil }
            let limit = 128
            guard cleaned.count > limit else { return cleaned }
            let suffixLimit = max(1, limit - 1)
            var suffix = String(cleaned.suffix(suffixLimit))
            if let firstWhitespace = suffix.firstIndex(where: { $0.isWhitespace }),
               firstWhitespace != suffix.startIndex
            {
                suffix = String(suffix[suffix.index(after: firstWhitespace)...])
            }
            if suffix.count > suffixLimit {
                suffix = String(suffix.suffix(suffixLimit))
            }
            return "…" + suffix
        }
    #endif

    private func handleStreamResult(_ result: AIStreamResult, session: TabSession, runID: UUID, runAttemptID: UUID) async {
        if result.type == "tool_call" || result.type == "tool_result" { _ = await w25_ensureRunService() }
        await runtimeHost.w25_handleStreamResult(result, session: session, runID: runID, runAttemptID: runAttemptID)
    }

    // MARK: - Tool Event Filtering

    static func isRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolName(name)
    }

    static func isExplicitRepoPromptTool(_ name: String) -> Bool {
        MCPIntegrationHelper.isRepoPromptToolNameWithServerPrefix(name)
    }

    func makeRunCancelTarget(
        tabID: UUID,
        session: TabSession,
        expectedPendingUserInputReceipt: CodexServerRequestReceipt? = nil
    ) async -> AgentRunCancelTarget {
        await runtimeHost.w25_makeRunCancelTarget(
            tabID: tabID,
            session: session,
            expectedPendingUserInputReceipt: expectedPendingUserInputReceipt
        )
    }

    /// Cancel the agent run for a tab.
    ///
    /// Terminal publication and synchronous provider detachment are the default return point.
    /// Callers that destroy provider-owned infrastructure can explicitly await terminal teardown.
    func cancelAgentRun(
        tabID: UUID,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished,
        origin: AgentModeRunService.CancellationOrigin = .explicitStop
    ) async {
        await runtimeHost.w25_cancelAgentRun(
            tabID: tabID,
            completion: completion,
            origin: origin,
            approvalStore: applyEditsApprovalStore,
            ensureRunService: { [weak self] in
                _ = await self?.w25_ensureRunService()
            },
            onRetiredManagedStop: { [weak self] retiredTabID in
                self?.requestUIRefresh(tabID: retiredTabID, urgent: true)
            }
        )
    }

    /// Releases a managed-Stop gate whose cleanup never started, or whose started teardown
    /// outlived its deadline after the run already settled. Never retires an executing
    /// cleanup inside its deadline. Shared by every local Stop surface and local submission,
    /// because a settled run no longer shows a Stop control.
    @discardableResult
    func retireTimedOutManagedStopIfEligible(_ session: TabSession) async -> Bool {
        guard let tabID = await runtimeHost.w25_retireTimedOutManagedStopIfEligible(for: session) else {
            return false
        }
        requestUIRefresh(tabID: tabID, urgent: true)
        return true
    }

    /// Cancel a render-time run target, refusing if the live tab no longer matches that target.
    /// - Returns: `true` when cancellation was routed to the guarded target; `false` when refused.
    @discardableResult
    func cancelAgentRun(
        target: AgentRunCancelTarget,
        completion: AgentModeRunService.CancellationCompletion = .terminalPublished
    ) async -> Bool {
        let outcome = await runtimeHost.w25_cancelAgentRun(
            target: target,
            completion: completion,
            approvalStore: applyEditsApprovalStore,
            ensureRunService: { [weak self] in
                _ = await self?.w25_ensureRunService()
            },
            onRetiredManagedStop: { [weak self] retiredTabID in
                self?.requestUIRefresh(tabID: retiredTabID, urgent: true)
            }
        )
        switch outcome {
        case .cancelled:
            return true
        case .rejectedPendingStop:
            resyncAfterRejectedCancelTarget(target)
            return false
        case let .rejected(snapshot):
            logRejectedCancelTarget(target, snapshot: snapshot)
            resyncAfterRejectedCancelTarget(target)
            return false
        }
    }

    private func logRejectedCancelTarget(
        _ target: AgentRunCancelTarget,
        snapshot: AgentSessionRuntimeHost.W25CancelTargetRejectionSnapshot
    ) {
        Self.steeringDebugLog(
            "[AgentCancelTarget] rejected reason=\(snapshot.reason) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(snapshot.liveRunID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.cancelTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": snapshot.reason,
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(snapshot.liveRunID),
                    "expectedAgentSessionID": perfRecorder.shortID(target.expectedActiveAgentSessionID),
                    "liveAgentSessionID": perfRecorder.shortID(snapshot.liveAgentSessionID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(snapshot.liveRunAttemptID),
                    "expectedPendingInputRequestID": target.expectedPendingUserInputReceipt?.requestID.displayValue ?? "nil",
                    "livePendingInputRequestID": snapshot.livePendingInputRequestID ?? "nil",
                    "liveRunState": snapshot.liveRunStateRaw
                ]
            )
        #endif
    }

    private func resyncAfterRejectedCancelTarget(_ target: AgentRunCancelTarget) {
        if let currentTabID, currentTabID == target.tabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        requestUIRefresh(tabID: target.tabID, urgent: true)
        if let currentTabID, currentTabID != target.tabID {
            requestUIRefresh(tabID: currentTabID, urgent: true)
        }
    }

    func claimComposerSubmitAttempt(_ attempt: AgentComposerSubmitAttempt) async -> AgentComposerSubmitClaimResult {
        await claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: true)
    }

    /// Internal rather than private because a cross-session send must claim a target tab that is
    /// almost never the focused tab in its window. Passing `requireActiveTabOwnership: false` is the
    /// only supported way to do that; nothing else about the admission machinery is relaxed.
    func claimComposerSubmitAttempt(
        _ attempt: AgentComposerSubmitAttempt,
        requireActiveTabOwnership: Bool,
        awaitsExecutor: Bool = false,
        allowsPendingStartWithdrawal: Bool = true
    ) async -> AgentComposerSubmitClaimResult {
        let target = attempt.target
        if requireActiveTabOwnership, currentTabID != target.tabID {
            let rejection = AgentComposerSubmitClaimRejection.targetRejected(reason: "inactive_composer_tab")
            logRejectedSubmitTarget(
                target,
                session: sessions[target.tabID],
                reason: rejection.diagnosticReason,
                attempt: attempt
            )
            resyncAfterRejectedSubmitTarget(target)
            return .rejected(rejection)
        }
        let source = sessions[target.tabID]
        let presentationRejection = submitTargetRejectionReason(target, session: source)
        let activeWorkspaceID = workspaceManager?.activeWorkspaceID
        let foregroundCarrier = workspaceManager?.composeTab(with: target.tabID)
        let (result, acceptedLog) = await runtimeHost.w25_claimComposerSubmitAttempt(
            attempt,
            presentationRejection: presentationRejection,
            foregroundDraftCarrierProvider: { workspaceID, tabID in
                guard activeWorkspaceID == workspaceID, foregroundCarrier?.id == tabID else { return nil }
                return foregroundCarrier
            },
            awaitsExecutor: awaitsExecutor,
            allowsPendingStartWithdrawal: allowsPendingStartWithdrawal
        )
        switch result {
        case .claimed:
            if let acceptedLog {
                logComposerSubmitClaimAccepted(acceptedLog)
            }
        case let .rejected(rejection):
            logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: rejection.diagnosticReason, attempt: attempt)
            resyncAfterRejectedSubmitTarget(target)
        }
        return result
    }

    @discardableResult
    func releaseComposerSubmitClaim(_ claim: AgentComposerSubmitClaim) async -> Bool {
        let (released, releaseLog) = await runtimeHost.w25_releaseComposerSubmitClaim(claim)
        logComposerSubmitClaimRelease(releaseLog, accepted: released)
        return released
    }

    func clearComposerDraftIfUnchanged(for claim: AgentComposerSubmitClaim) async {
        await runtimeHost.w25_clearComposerDraftIfUnchanged(for: claim)
    }

    func submitTargetRejectionReason(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        validateSubmissionToken: Bool = true
    ) -> String? {
        if hasDetachedClosingPresentation { return "presentation_closed" }
        let liveHasLinkedSession = hasLinkedAgentSession(for: target.tabID)
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let snapshot = w25_liveTabSnapshot(for: session?.tabID ?? target.tabID, session: session)
        let liveRunState = snapshot?.runState ?? .idle
        let liveRunID = snapshot?.activeRunID
        let liveRunAttemptID = snapshot?.activeRunAttemptID
        let liveInitialStartLocation = initialStartLocationProps(tabID: target.tabID)?.selection

        if let snapshot,
           snapshot.sessionObjectID != target.expectedSourceTabSessionIdentity
        {
            return "source_session_identity_mismatch"
        }
        if snapshot?.restorationAdmissionFailureMessage != nil {
            return "restoration_unavailable"
        }
        if validateSubmissionToken, snapshot?.composerSubmissionToken != target.expectedSubmissionToken {
            return "submission_token_mismatch"
        }
        if workspaceSwitchInFlight, (target.expectedInitialStartLocation ?? .local) == .local {
            return "workspace_switch_in_flight"
        }

        switch target.route {
        case .existingAgentSession:
            guard liveHasLinkedSession else { return "linked_state_mismatch" }
            guard let expectedSourceAgentSessionID = target.expectedSourceAgentSessionID else {
                return "missing_expected_agent_session_id"
            }
            guard liveSourceAgentSessionID == expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            return nil
        case .createAgentSessionFromSourceTab:
            guard !liveHasLinkedSession else { return "linked_state_mismatch" }
            guard liveSourceAgentSessionID == target.expectedSourceAgentSessionID else {
                return "agent_session_id_mismatch"
            }
            guard liveRunState == target.expectedRunState else {
                return "run_state_mismatch"
            }
            if liveRunState.isActive, target.expectedRunID == nil {
                return "missing_expected_run_id"
            }
            guard liveRunID == target.expectedRunID else {
                return "run_id_mismatch"
            }
            guard liveRunAttemptID == target.expectedRunAttemptID else {
                return "run_attempt_id_mismatch"
            }
            guard liveInitialStartLocation == target.expectedInitialStartLocation else {
                return "initial_start_location_mismatch"
            }
            if liveSourceAgentSessionID != nil || liveRunState.isActive || liveRunID != nil || liveRunAttemptID != nil {
                return "unlinked_source_has_run_identity"
            }
            return nil
        }
    }

    func logRejectedSubmitTarget(
        _ target: AgentComposerSubmitTarget,
        session: TabSession?,
        reason: String,
        attempt: AgentComposerSubmitAttempt? = nil,
        activeAttempt: AgentComposerSubmitAttempt? = nil
    ) {
        let liveSourceAgentSessionID = composerSourceAgentSessionID(tabID: target.tabID, session: session)
        let snapshot = runtimeHost.w25_cachedTabSnapshot(for: session?.tabID ?? target.tabID)
        let reportedAttemptID = attempt?.id ?? snapshot?.activeComposerSubmitAttemptID
        let reportedActiveAttemptID = activeAttempt?.id ?? snapshot?.activeComposerSubmitAttemptID
        Self.steeringDebugLog(
            "[AgentSubmitTarget] rejected reason=\(reason) attempt=\(reportedAttemptID?.uuidString ?? "nil") activeClaim=\(reportedActiveAttemptID?.uuidString ?? "nil") route=\(target.route.rawValue) targetTab=\(target.tabID) expectedRun=\(target.expectedRunID?.uuidString ?? "nil") liveRun=\(snapshot?.activeRunID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitTarget.rejected",
                tabID: target.tabID,
                fields: [
                    "reason": reason,
                    "attemptID": perfRecorder.shortID(reportedAttemptID),
                    "activeClaimID": perfRecorder.shortID(reportedActiveAttemptID),
                    "route": target.route.rawValue,
                    "targetTabID": perfRecorder.shortID(target.tabID),
                    "currentTabID": perfRecorder.shortID(currentTabID),
                    "expectedSourceTabSessionIdentity": String(describing: target.expectedSourceTabSessionIdentity),
                    "liveSourceTabSessionIdentity": snapshot.map { String(describing: $0.sessionObjectID) } ?? "nil",
                    "expectedSourceAgentSessionID": perfRecorder.shortID(target.expectedSourceAgentSessionID),
                    "liveSourceAgentSessionID": perfRecorder.shortID(liveSourceAgentSessionID),
                    "expectedPersistentBindingSessionID": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.sessionID),
                    "livePersistentBindingSessionID": perfRecorder.shortID(snapshot?.persistentBinding?.sessionID),
                    "expectedPersistentBindingGeneration": perfRecorder.shortID(target.expectedPersistentBindingIdentity?.generation),
                    "livePersistentBindingGeneration": perfRecorder.shortID(snapshot?.persistentBinding?.generation),
                    "expectedBindingTransitionGeneration": String(target.expectedBindingTransitionGeneration),
                    "liveBindingTransitionGeneration": snapshot.map { String($0.bindingTransitionGeneration) } ?? "nil",
                    "liveBindingTransitionInProgress": String(snapshot?.bindingTransitionInProgress ?? false),
                    "expectedRunState": target.expectedRunState.rawValue,
                    "liveRunState": snapshot?.runState.rawValue ?? "idle",
                    "expectedRunID": perfRecorder.shortID(target.expectedRunID),
                    "liveRunID": perfRecorder.shortID(snapshot?.activeRunID),
                    "expectedRunAttemptID": perfRecorder.shortID(target.expectedRunAttemptID),
                    "liveRunAttemptID": perfRecorder.shortID(snapshot?.activeRunAttemptID),
                    "expectedSubmissionToken": perfRecorder.shortID(target.expectedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(snapshot?.composerSubmissionToken)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimAccepted(
        _ log: AgentSessionRuntimeHost.W25SubmitClaimAcceptedSnapshot
    ) {
        Self.steeringDebugLog(
            "[AgentSubmitClaim] accepted attempt=\(log.attemptID) targetTab=\(log.sourceTabID) token=\(log.capturedSubmissionToken)"
        )
        #if DEBUG
            perfRecorder.event(
                "agent.submitClaim.accepted",
                tabID: log.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(log.attemptID),
                    "sourceTabSessionIdentity": log.sourceTabSessionIdentityDescription,
                    "capturedSubmissionToken": perfRecorder.shortID(log.capturedSubmissionToken),
                    "liveSubmissionToken": perfRecorder.shortID(log.liveSubmissionToken),
                    "inputRevision": String(log.inputRevision),
                    "persistentBindingSessionID": perfRecorder.shortID(log.persistentBindingSessionID),
                    "persistentBindingGeneration": perfRecorder.shortID(log.persistentBindingGeneration),
                    "bindingTransitionGeneration": String(log.bindingTransitionGeneration),
                    "composerTargetPublishedNil": String(currentTabID != log.sourceTabID || ui.composer.props.submitTarget == nil)
                ]
            )
        #endif
    }

    private func logComposerSubmitClaimRelease(
        _ log: AgentSessionRuntimeHost.W25SubmitClaimReleaseSnapshot,
        accepted: Bool
    ) {
        Self.steeringDebugLog(
            "[AgentSubmitClaim] release accepted=\(accepted) attempt=\(log.attemptID) targetTab=\(log.sourceTabID) activeClaim=\(log.activeClaimID?.uuidString ?? "nil")"
        )
        #if DEBUG
            perfRecorder.event(
                accepted ? "agent.submitClaim.released" : "agent.submitClaim.releaseSkipped",
                tabID: log.sourceTabID,
                fields: [
                    "attemptID": perfRecorder.shortID(log.attemptID),
                    "activeClaimID": perfRecorder.shortID(log.activeClaimID),
                    "sourceTabSessionIdentity": log.sourceTabSessionIdentityDescription,
                    "liveSourceTabSessionIdentity": log.liveSourceTabSessionIdentityDescription,
                    "currentTabID": perfRecorder.shortID(currentTabID)
                ]
            )
        #endif
    }

    func resyncAfterRejectedSubmitTarget(_ target: AgentComposerSubmitTarget) {
        if let currentTabID {
            syncActiveUIState(tabID: currentTabID, invalidation: [.composer, .runInteraction])
        }
        if currentTabID != target.tabID {
            requestUIRefresh(tabID: target.tabID, urgent: true)
        }
    }

    func oracleToolSettlementCallbacks(tabID: UUID, sessionID: UUID?, runID: UUID?, invocationID: UUID, toolName: String) async -> OracleToolSettlementCallbacks? {
        await runtimeHost.w25_oracleToolSettlementCallbacks(
            tabID: tabID,
            sessionID: sessionID,
            runID: runID,
            invocationID: invocationID,
            toolName: toolName
        )
    }

    /// Cancel all active MCP tool executions for a given runID.
    @discardableResult
    func cancelActiveToolsForRun(runID: UUID, reason: String? = nil) -> Int {
        runtimeHost.route.toolExecutionRuntime.cancelActiveToolsForRun(runID: runID, reason: reason)
    }

    // MARK: - Share Thoughts (MCP Tool Support)

    /// Share agent thoughts/reasoning with the user (called by MCP tools)
    /// Adds a thinking-style message to the target tab's chat transcript.
    /// Falls back to the active tab when no explicit tab ID is provided.
    func shareThoughts(_ thoughts: String, title: String? = nil, tabID: UUID? = nil) {
        guard let resolvedTabID = tabID ?? currentTabID else { return }
        let host = runtimeHost
        Task { @MainActor [weak self] in
            guard let self, runtimeHost === host else { return }
            let session = await session(for: resolvedTabID)
            guard await host.w25_shareThoughts(thoughts, title: title, tabID: resolvedTabID),
                  runtimeHost === host else { return }
            updateBindingsFromSession(session)
        }
    }

    func shareThoughts(
        _ thoughts: String,
        title: String? = nil,
        target: AgentSessionLifecycleAuthority.MutationTarget
    ) throws {
        _ = try requireCurrentAgentSessionLifecycleTarget(target, intent: .shareThoughts)
        if let message = runtimeHost.w25_cachedTabSnapshot(for: target.tabID)?.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        shareThoughts(thoughts, title: title, tabID: target.tabID)
    }

    // MARK: - Wait for Instruction (MCP Tool Support)

    static func shouldHideAgentToolFromTranscript(_ name: String?) -> Bool {
        AgentTranscriptIO.shouldHideToolFromTranscript(name)
    }

    /// Wait for the user to provide the next instruction (called by MCP tools)
    func waitForNextUserInstruction(
        tabID: UUID,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil
    ) async throws -> UserInstructionResponse {
        let original = await session(for: tabID)
        // Compose the existing cancellation owner now; a timeout must not need a live VM to
        // lazily create execution services, including for an otherwise unowned instruction wait.
        if timeoutSeconds != nil { _ = await makeRunServiceAsync() }
        let host = runtimeHost
        let originalObjectID = ObjectIdentifier(original)
        return try await host.w25_waitForNextUserInstruction(
            tabID: tabID,
            expectedSessionObjectID: originalObjectID,
            prompt: prompt,
            timeoutSeconds: timeoutSeconds,
            ensureSessionReady: { [weak self] in
                guard let self else { return originalObjectID }
                let ready = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
                return ObjectIdentifier(ready)
            },
            requireLifecycleTarget: lifecycleTarget.map { target in
                { [weak self] in
                    guard let self else {
                        throw MCPError.invalidParams("The Agent session changed while preparing to wait.")
                    }
                    _ = try requireCurrentAgentSessionLifecycleTarget(
                        target,
                        intent: .waitForInstruction
                    )
                }
            },
            augmentProviderText: { [weak self] providerText, agent, skipsSlashExpansion in
                guard let self, let liveSession = sessions[tabID] else { return providerText }
                return await augmentUserMessageForProviderSend(
                    providerText,
                    agent: agent,
                    session: liveSession,
                    skipsSlashExpansion: skipsSlashExpansion
                )
            },
            restoreComposerDraft: { [weak self] draft in
                self?.restoreComposerDraft(
                    tabID: tabID,
                    text: draft,
                    message: "Restored local queued instruction after refused preparation",
                    strategy: .prependAlways
                )
            }
        )
    }

    func waitForNextUserInstruction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        prompt: String? = nil,
        timeoutSeconds: TimeInterval? = nil
    ) async throws -> UserInstructionResponse {
        try await waitForNextUserInstruction(
            tabID: target.tabID,
            prompt: prompt,
            timeoutSeconds: timeoutSeconds,
            lifecycleTarget: target
        )
    }

    // MARK: - Ask User Question (MCP Tool Support)

    /// Legacy single-question adapter retained until the public MCP ask_user schema migrates.
    func askUserQuestion(
        tabID: UUID,
        question: String,
        options: [String]? = nil,
        context: String? = nil,
        multiSelect: Bool = false,
        timeoutSeconds: TimeInterval = ContextBuilderDefaults.questionTimeoutSeconds
    ) async throws -> UserQuestionResponse {
        let questionID = "response"
        let interaction = AgentAskUserInteraction(
            title: "Question",
            context: context,
            timeoutSeconds: timeoutSeconds,
            questions: [
                AgentAskUserQuestion(
                    id: questionID,
                    question: question,
                    options: (options ?? []).map { AgentAskUserOption(label: $0) },
                    allowsMultiple: multiSelect,
                    allowsCustom: true
                )
            ]
        )
        let response = try await askUser(tabID: tabID, interaction: interaction)
        if response.timedOut {
            return .timeout(elapsedSeconds: response.elapsedSeconds)
        }
        if response.skipped {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        let answer = response.answersByQuestionID[questionID]
        if answer?.skipped == true {
            return .skipped(elapsedSeconds: response.elapsedSeconds)
        }
        return .answered(answer?.answers.joined(separator: "\n") ?? "", elapsedSeconds: response.elapsedSeconds)
    }

    func canPresentAskUserInteraction(tabID: UUID) -> Bool {
        runtimeHost.w25_cachedTabSnapshot(for: tabID)?.canPresentAskUserInteraction == true
    }

    func askUserInteraction(
        tabID: UUID,
        interaction: AgentAskUserInteraction
    ) async throws -> AgentAskUserResponse {
        try await askUser(tabID: tabID, interaction: interaction)
    }

    func askUserInteraction(
        target: AgentSessionLifecycleAuthority.MutationTarget,
        interaction: AgentAskUserInteraction,
        preparePresentation: (@MainActor (AgentSessionRuntimeStore.Command) async throws -> Void)? = nil
    ) async throws -> AgentAskUserResponse {
        try await askUser(
            tabID: target.tabID,
            interaction: interaction,
            lifecycleTarget: target,
            preparePresentation: preparePresentation
        )
    }

    func askUser(
        tabID: UUID,
        interaction: AgentAskUserInteraction,
        lifecycleTarget: AgentSessionLifecycleAuthority.MutationTarget? = nil,
        preparePresentation: (@MainActor (AgentSessionRuntimeStore.Command) async throws -> Void)? = nil
    ) async throws -> AgentAskUserResponse {
        try Task.checkCancellation()
        let original = await session(for: tabID)
        let host = runtimeHost
        let originalObjectID = ObjectIdentifier(original)
        return try await host.w25_askUser(
            tabID: tabID,
            expectedSessionObjectID: originalObjectID,
            interaction: interaction,
            approvalStore: applyEditsApprovalStore,
            ensureSessionReady: { [weak self] in
                guard let self else { return originalObjectID }
                let ready = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: true)
                return ObjectIdentifier(ready)
            },
            requireLifecycleTarget: lifecycleTarget.map { target in
                { [weak self] in
                    guard let self else {
                        throw MCPError.invalidParams("The Agent session changed while preparing its question.")
                    }
                    _ = try requireCurrentAgentSessionLifecycleTarget(target, intent: .askUser)
                }
            },
            preparePresentation: preparePresentation
        )
    }

    #if DEBUG
        func test_settleRejectedACPSteeringSubmission(
            id: UUID, session: TabSession, stopFence: AgentRunStartStopFence
        ) async {
            await runtimeHost.w25_test_settleRejectedACPSteeringSubmission(
                id: id,
                session: session,
                stopFence: stopFence
            )
        }

        func test_submitWaitingClaudeAttachment(
            session: TabSession,
            text: String,
            attachment: AgentFileAttachment
        ) async -> UserTurnSubmissionResult {
            let tabID = sessions.first(where: { $0.value === session })?.key ?? session.tabID
            return await submitPreparedUserTurn(
                tabID: tabID, session: session, trimmedText: text,
                attachmentsToSend: [attachment], taggedFilesToSend: [], activeWorkflow: nil
            )
        }

        func test_resumeStaleACPFlush(
            session: TabSession, runID: UUID, runAttemptID: UUID, stopFence: AgentRunStartStopFence
        ) async {
            await runtimeHost.w25_test_resumeStaleACPFlush(
                session: session,
                runID: runID,
                runAttemptID: runAttemptID,
                stopFence: stopFence
            )
        }

        func test_requeueDequeuedACPSteeringAfterStop(
            _ instructions: [TabSession.ACPSteeringInstruction],
            session: TabSession, stopFence: AgentRunStartStopFence
        ) async {
            await runtimeHost.w25_test_requeueDequeuedACPSteeringAfterStop(
                instructions,
                session: session,
                stopFence: stopFence
            )
        }
    #endif

    @discardableResult
    func prepareAgentRunCancellation(
        session: TabSession,
        intent: DomainAgentRunCancellationIntent,
        origin: AgentModeRunService.CancellationOrigin
    ) async -> (@MainActor () async -> Void)? {
        await runtimeHost.w25_prepareAgentRunCancellation(
            session: session,
            intent: intent,
            origin: origin,
            approvalStore: applyEditsApprovalStore
        )
    }

    // MARK: - Helpers

    func buildInitialThreadMessageIfNeeded(
        tabID: UUID,
        session: TabSession,
        initialMessage: String,
        assumeFreshProvider: Bool = false
    ) async -> String {
        let providerInput = await providerInputRuntimeAsync()
        return await runtimeHost.w25_buildInitialThreadMessageIfNeeded(
            tabID: tabID,
            expectedSessionObjectID: ObjectIdentifier(session),
            initialMessage: initialMessage,
            assumeFreshProvider: assumeFreshProvider,
            providerInput: providerInput,
            captureInput: { [weak self] in
                guard let self, let live = sessions[tabID] else { return nil }
                return captureInitialThreadInput(
                    tabID: tabID,
                    workspace: providerWorkspaceSource(tabID: tabID, session: live)
                )
            }
        )
    }

    private func buildInitialThreadContextBlock(tabID: UUID) async -> String? {
        let context = await initialThreadContext(tabID: tabID, session: sessions[tabID])
        let block = AgentSessionProviderInputRuntime.composeInitialThreadMessage(
            initialMessage: "",
            fileTree: context.fileTree,
            promptText: context.promptText
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.isEmpty else { return nil }
        return block
    }

    private func initialThreadContext(tabID: UUID, session: TabSession?) async -> (fileTree: String, promptText: String?) {
        guard let input = captureInitialThreadInput(tabID: tabID, workspace: providerWorkspaceSource(tabID: tabID, session: session)) else {
            return ("", nil)
        }
        return await providerInputRuntimeAsync().initialThreadContext(input)
    }

    /// Capture presentation-owned prompt/selection values only; no provider input work or session mutation.
    func captureInitialThreadInput(
        tabID: UUID, workspace: AgentSessionProviderInputRuntime.WorkspaceSource?
    ) -> AgentSessionProviderInputRuntime.InitialThreadInput? {
        guard let promptManager, let workspace else { return nil }
        let isActiveTab = tabID == currentTabID
        if isActiveTab {
            workspaceManager?.publishActiveComposeTabSnapshot(commitToMemory: true)
        }
        let tabState = workspaceManager?.composeTab(with: tabID)
        let promptText = isActiveTab ? promptManager.promptText : tabState?.promptText
        let selection = tabState?.selection ?? StoredSelection()
        return .init(workspace: workspace, selection: selection, promptText: promptText)
    }

    nonisolated static func composeClaudeResumeRecoveryHandoffPayload(
        sourceTabName: String, sourceAgentName: String, transcriptXML: String,
        initialThreadContextBlock: String?, deliveryID: String
    ) -> String {
        AgentSessionHandoffRuntime.composeResumeRecoveryPayload(
            sourceTabName: sourceTabName, sourceAgentName: sourceAgentName,
            transcriptXML: transcriptXML, initialThreadContextBlock: initialThreadContextBlock,
            deliveryID: deliveryID
        )
    }

    nonisolated static func composeSessionHandoffPayload(
        sourceTabName: String,
        sourceAgentName: String,
        sourceModelName: String,
        fileContentsBlock: String?,
        transcriptXML: String,
        deliveryID: String
    ) -> String {
        let trimmedFileContentsBlock = fileContentsBlock?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTranscriptXML = transcriptXML.trimmingCharacters(in: .whitespacesAndNewlines)

        var payloadSections: [String] = []
        if let trimmedFileContentsBlock,
           !trimmedFileContentsBlock.isEmpty
        {
            payloadSections.append(trimmedFileContentsBlock)
        }
        return AgentSessionHandoffRuntime.forkedSessionEnvelope(
            sourceTabName: sourceTabName, deliveryID: deliveryID,
            introduction: "You are continuing a session started with \(sourceAgentName) (\(sourceModelName)). Below is a snapshot of the file system state analyzed by that agent, along with the exchange made with the user up until this point.",
            sections: payloadSections, transcriptXML: trimmedTranscriptXML
        )
    }

    func notifyAgentTurnComplete(for snapshot: AgentAttentionSessionSnapshot, preview: String?) {
        guard let state = attentionNotificationState(for: snapshot) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(
            .completed(preview: preview),
            for: state
        )
    }

    func notifyAgentTurnFailed(for snapshot: AgentAttentionSessionSnapshot, errorText: String?) {
        guard let state = attentionNotificationState(for: snapshot) else { return }
        NotificationService.shared.agentNotifications.postTurnOutcome(.failed(message: errorText), for: state)
    }

    /// Check if a tab has an active agent run
    func isTabRunning(_ tabID: UUID) -> Bool {
        tabsWithActiveAgentRun.contains(tabID)
    }

    func runState(for tabID: UUID) -> AgentSessionRunState {
        runtimeHost.w25_cachedTabSnapshot(for: tabID)?.runState ?? .idle
    }

    func isTabWaiting(_ tabID: UUID) -> Bool {
        let state = runState(for: tabID)
        return state == .waitingForUser || state == .waitingForQuestion || state == .waitingForApproval
    }

    /// Get pending structured ask_user interaction for a tab (for UI)
    func pendingAskUser(for tabID: UUID?) -> AgentAskUserPendingState? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingAskUser }
    }

    func pendingUserInputRequest(for tabID: UUID?) -> AgentRequestUserInputRequest? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingUserInputRequest }
    }

    func pendingApproval(for tabID: UUID?) -> AgentApprovalRequest? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingApproval }
    }

    func pendingCodexHookReview(for tabID: UUID?) -> AgentCodexHookReviewRequest? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingCodexHookReview }
    }

    func pendingPermissionsRequest(for tabID: UUID?) -> AgentPermissionsRequest? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingPermissionsRequest }
    }

    func pendingMCPElicitationRequest(for tabID: UUID?) -> AgentMCPElicitationRequest? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingMCPElicitationRequest }
    }

    func pendingApplyEditsReview(for tabID: UUID?) -> PendingApplyEditsReview? {
        tabID.flatMap { runtimeHost.w25_cachedTabInteraction(for: $0)?.pendingApplyEditsReview }
    }
}

extension AgentModeViewModel {
    @discardableResult
    func closeOracleBackgroundWindowAdmission() -> Task<Void, Never> {
        let host = runtimeHost
        let approvalStore = applyEditsApprovalStore
        return Task { @AgentSessionActor in
            host.w25_closeOracleBackgroundWindowAdmission(approvalStore: approvalStore)
        }
    }

    func joinOracleBackgroundWindowDrain() async {
        await runtimeHost.w25_joinOracleBackgroundWindowDrain(approvalStore: applyEditsApprovalStore)
    }
}
