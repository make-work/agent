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

extension AgentModeViewModel {
    // MARK: - User Interaction

    func hasCurrentRunCatalogRouteTokenInCurrentMCPServer(
        _ token: AgentSessionLinkRunCatalogRouteToken,
        tabID: UUID
    ) async -> Bool {
        await runtimeHost.w25HasCurrentRunCatalogRouteToken(token, tabID: tabID)
    }

    /// Submit a user message to the agent
    func submitUserMessage(_ text: String) {
        Task { [weak self] in
            _ = await self?.submitUserTurn(text: text)
        }
    }

    @discardableResult
    func submitUserTurn(text: String) async -> UserTurnSubmissionResult {
        guard let tabID = currentTabID else {
            return .blocked(message: "")
        }
        return await submitUserTurn(text: text, tabID: tabID)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(text: String) async -> UserTurnSubmissionResult {
        guard let sourceTabID = currentTabID else {
            return .blocked(message: "")
        }
        await w25_awaitPendingInitialStartLocation(for: sourceTabID)
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: nil) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(text: text, target: target)
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String, target: AgentComposerSubmitTarget, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin = .session,
        peerInput: (any AgentPeerComposerInput)? = nil, createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        await modelSelectionTask?.value
        await w25_awaitPendingInitialStartLocation(for: target.tabID)
        return await runtimeHost.w25SubmitUserTurnCreatingSessionIfNeeded(
            text: text, target: target, draftOrigin: draftOrigin, peerInput: peerInput,
            createOverride: w25CreateOverride(createAndActivateSessionTab),
            ui: w25FirstSendExecutionBridge, bridge: w25UserTurnBridge, local: w25LocalComposerBridge
        )
    }

    @discardableResult
    func executeComposerSubmitAttempt(
        text: String, claim: AgentComposerSubmitClaim, createAndActivateSessionTab: (() async -> UUID?)? = nil
    ) async -> UserTurnSubmissionResult {
        await modelSelectionTask?.value
        await w25_awaitPendingInitialStartLocation(for: claim.attempt.target.tabID)
        return await runtimeHost.w25ExecuteComposerSubmitAttempt(
            text: text, claim: claim, createOverride: w25CreateOverride(createAndActivateSessionTab),
            ui: w25FirstSendExecutionBridge, bridge: w25UserTurnBridge, local: w25LocalComposerBridge
        )
    }

    private func w25CreateOverride(_ callback: (() async -> UUID?)?) -> (@Sendable () async -> UUID?)? {
        guard let callback else { return nil }
        return { @MainActor in await callback() }
    }

    private var w25FirstSendExecutionBridge: AgentSessionRuntimeHost.W25FirstSendExecutionBridge {
        let host = runtimeHost
        let staleMessage = Self.staleComposerSubmitTargetMessage
        return .init(
            ensureReady: { [weak self] tabID in await self?.w25EnsureReady(tabID: tabID, host: host) },
            materialize: { [weak self] tabID in await self?.w25Materialize(tabID: tabID, host: host) },
            claim: { [weak self] attempt in await self?.w25Claim(attempt, host: host) ?? .rejected(.missingSession) },
            createTab: { [weak self] claim in await self?.w25CreateTab(claim, host: host) },
            rejectionReason: { [weak self] target, identity in
                guard let self else { return "source_session_identity_mismatch" }
                return await w25RejectionReason(target: target, identity: identity, host: host)
            },
            reject: { [weak self] target, reason in await self?.w25Reject(target: target, reason: reason, host: host) },
            syncComposer: { [weak self] tabID, pills, onlyIfCurrent in
                await self?.w25SyncComposer(tabID: tabID, pills: pills, onlyIfCurrent: onlyIfCurrent, host: host)
            },
            applyBindings: { [weak self] tabID, identity in
                await self?.w25ApplyBindings(tabID: tabID, identity: identity, host: host)
            },
            movePending: { [weak self] id, tabID in await self?.movePendingComposerSubmission(id: id, to: tabID) },
            hasWorkspaceResources: { [weak self] in await self?.w25HasWorkspaceResources() == true },
            admitWorktree: { [weak self] id in
                guard let self else {
                    throw AgentSessionWorktreeRuntime.InitialPreparationError.unavailable(staleMessage)
                }
                return try await w25AdmitWorktree(sessionID: id, host: host)
            },
            sessionName: { [weak self] in await self?.resolvedSessionDisplayName(for: $0) ?? "" },
            discardInfo: { [weak self] tabID in
                await self?.w25DiscardInfo(tabID: tabID, host: host) ?? (false, true, false, false)
            },
            closeCarrier: { [weak self] tabID, isCurrent in
                await self?.w25CloseCarrier(tabID: tabID, host: host, isCurrent: isCurrent)
            },
            removeUncarriedSession: { [weak self] tabID in
                await self?.w25RemoveUncarriedSession(tabID: tabID, host: host)
            },
            focusSource: { [weak self] tabID in await self?.w25FocusSource(tabID: tabID, host: host) }
        )
    }

    private func w25EnsureReady(tabID: UUID, host: AgentSessionRuntimeHost) async -> ObjectIdentifier? {
        let session = await ensureSessionReady(tabID: tabID)
        return runtimeHost === host ? ObjectIdentifier(session) : nil
    }

    private func w25Materialize(tabID: UUID, host: AgentSessionRuntimeHost) async -> ObjectIdentifier? {
        guard runtimeHost === host else { return nil }
        return await ObjectIdentifier(session(for: tabID))
    }

    private func w25Claim(_ attempt: AgentComposerSubmitAttempt, host: AgentSessionRuntimeHost) async -> AgentComposerSubmitClaimResult {
        guard runtimeHost === host else { return .rejected(.missingSession) }
        return await claimComposerSubmitAttempt(attempt, requireActiveTabOwnership: false)
    }

    private func w25CreateTab(_ claim: AgentComposerSubmitClaim, host: AgentSessionRuntimeHost) async -> UUID? {
        guard runtimeHost === host else { return nil }
        return await createAndActivateSessionTab(composerClaim: claim)
    }

    private func w25RejectionReason(
        target: AgentComposerSubmitTarget, identity: ObjectIdentifier, host: AgentSessionRuntimeHost
    ) -> String? {
        guard runtimeHost === host, let session = sessions[target.tabID], ObjectIdentifier(session) == identity else {
            return "source_session_identity_mismatch"
        }
        return submitTargetRejectionReason(target, session: session, validateSubmissionToken: false)
    }

    private func w25Reject(target: AgentComposerSubmitTarget, reason: String, host: AgentSessionRuntimeHost) {
        guard runtimeHost === host else { return }
        logRejectedSubmitTarget(target, session: sessions[target.tabID], reason: reason)
        resyncAfterRejectedSubmitTarget(target)
    }

    private func w25SyncComposer(tabID: UUID, pills: Bool, onlyIfCurrent: Bool, host: AgentSessionRuntimeHost) {
        guard runtimeHost === host, !onlyIfCurrent || currentTabID == tabID else { return }
        syncComposerUIState(tabID: tabID)
        if pills { ui.statusPills.update(makeStatusPillsSnapshot()) }
    }

    private func w25ApplyBindings(tabID: UUID, identity: ObjectIdentifier, host: AgentSessionRuntimeHost) {
        guard runtimeHost === host, currentTabID == tabID,
              let session = sessions[tabID], ObjectIdentifier(session) == identity else { return }
        applySessionToBindings(session)
    }

    private func w25HasWorkspaceResources() -> Bool {
        workspaceManager?.activeWorkspace?.repoPaths.first != nil && promptManager != nil
    }

    private func w25AdmitWorktree(sessionID: UUID, host: AgentSessionRuntimeHost) async throws -> AgentSessionWorktreeRuntime.Admission {
        guard runtimeHost === host else {
            throw AgentSessionWorktreeRuntime.InitialPreparationError.unavailable(Self.staleComposerSubmitTargetMessage)
        }
        return try await admitWorktreeTransition(forSessionID: sessionID)
    }

    private func w25DiscardInfo(tabID: UUID, host: AgentSessionRuntimeHost) -> (Bool, Bool, Bool, Bool) {
        guard runtimeHost === host else { return (false, true, false, false) }
        return (
            true, workspaceManager?.composeTab(with: tabID)?.isPinned == true,
            promptManager?.currentComposeTabs.contains { $0.id == tabID } == true, currentTabID == tabID
        )
    }

    /// `isCurrent` asks the session on its own actor, last before the tab goes. The check on the main
    /// actor covers what the user can still type or attach until then.
    private func w25CloseCarrier(
        tabID: UUID, host: AgentSessionRuntimeHost, isCurrent: @escaping @Sendable () async -> Bool
    ) async {
        guard runtimeHost === host else { return }
        _ = await promptManager?.closeComposeTab(
            tabID, deletionOrigin: .automaticDiscard,
            isMutationContextCurrent: { [weak self] in
                let draft = host.w25CachedDraftState(for: tabID)
                return self?.runtimeHost === host && self?.workspaceManager?.composeTab(with: tabID)?.isPinned != true
                    && draft.snapshot.text.isEmpty && draft.pendingAttachments.isEmpty && draft.pendingTaggedFiles.isEmpty
                    && self?.pendingFileIntakesByTabID[tabID] == nil
            },
            postPreflightAsyncValidation: isCurrent
        )
    }

    private func w25RemoveUncarriedSession(tabID: UUID, host: AgentSessionRuntimeHost) {
        guard runtimeHost === host else { return }
        removeRuntimeSession(tabID: tabID)
        sessionIndexStore.removeSortDate(forTabID: tabID)
        removePendingUIRefresh(for: tabID)
    }

    private func w25FocusSource(tabID: UUID, host: AgentSessionRuntimeHost) async {
        guard runtimeHost === host else { return }
        await promptManager?.switchComposeTab(tabID, focusIntent: .preservesLiveText)
    }

    private var w25LocalComposerBridge: AgentSessionRuntimeHost.W25LocalComposerBridge {
        .init(
            projectBinding: { [weak self] tabID, sessionID, workspaceID in
                await self?.w25ProjectBinding(tabID: tabID, sessionID: sessionID, workspaceID: workspaceID)
            },
            movePending: { [weak self] attemptID, tabID in await self?.movePendingComposerSubmission(id: attemptID, to: tabID) },
            armComputerUse: { [self] session, isCurrent in
                await armComputerUseForLocalUser(session: session, inputIsCurrent: isCurrent)
            }
        )
    }

    private func w25ProjectBinding(tabID: UUID, sessionID: UUID, workspaceID: UUID) {
        _ = workspaceManager?.compareAndSetActiveAgentSessionID(
            expected: nil, replacement: sessionID, forTabID: tabID, inWorkspaceID: workspaceID
        )
    }

    func sendFromForegroundDraft(
        _ text: String, claim: AgentComposerSubmitClaim, host: AgentSessionRuntimeHost, draft: ComposeTabState
    ) async -> UserTurnSubmissionResult {
        await runtimeHost.w25SendFromForegroundDraft(text, claim: claim, host: host, draft: draft, bridge: w25UserTurnBridge, local: w25LocalComposerBridge)
    }

    func submitClaimedComposerUserTurn(
        text: String, claim: AgentComposerSubmitClaim, session: TabSession, destinationTabID: UUID, stopFence: AgentRunStartStopFence? = nil
    ) async -> UserTurnSubmissionResult {
        await runtimeHost.w25SubmitClaimedComposerUserTurn(
            text: text, claim: claim, session: session, destinationTabID: destinationTabID, stopFence: stopFence,
            bridge: w25UserTurnBridge, local: w25LocalComposerBridge
        )
    }

    @discardableResult
    func submitUserTurnCreatingSessionIfNeeded(
        text: String,
        sourceTabID: UUID,
        createAndActivateSessionTab: @escaping () async -> UUID?
    ) async -> UserTurnSubmissionResult {
        guard let target = makeComposerSubmitTarget(tabID: sourceTabID, session: nil) else {
            return .blocked(message: Self.staleComposerSubmitTargetMessage)
        }
        return await submitUserTurnCreatingSessionIfNeeded(
            text: text,
            target: target,
            createAndActivateSessionTab: createAndActivateSessionTab
        )
    }

    func isFreshFirstSendDestination(_ session: TabSession) async -> Bool {
        await runtimeHost.w25IsFreshFirstSendDestination(session)
    }

    func preflightInitialUserTurn(
        text: String, session: TabSession, draftOrigin: AgentComposerSubmitAttempt.DraftOrigin = .session
    ) async -> UserTurnSubmissionResult? {
        await runtimeHost.w25PreflightInitialUserTurn(text: text, session: session, draftOrigin: draftOrigin, bridge: w25UserTurnBridge)
    }

    var w25UserTurnBridge: AgentSessionRuntimeHost.W25UserTurnBridge {
        let hasAvailable = hasAvailableAgentProviders
        let host = runtimeHost
        let codexFenceMessage = CodexManagedSessionFence.shared.isFenced ? CodexManagedSessionFence.blockedMessage : nil
        return .init(
            prepared: w25PreparedTurnBridge, availability: agentAvailabilityContext,
            materialize: { [self] tabID in await session(for: tabID) },
            unavailableMessage: { agent in
                if let message = agent.switchedOffMessage { return message }
                if hasAvailable {
                    return "\(agent.displayName) is not connected. Fork or start a new chat to switch providers, or connect it in Settings."
                }
                return "Connect a CLI provider in Settings before starting Agent Mode."
            },
            retireTimedOutStop: { [weak host] session in
                guard let host, host.w25_retireTimedOutManagedStopIfEligible(for: session) != nil else { return false }
                host.scope.presentation.requestUIRefresh(for: session, urgent: true)
                return true
            },
            refreshSkills: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleSkillCatalogRefresh()
                }
            },
            codexFenceMessage: { codexFenceMessage },
            hydrate: { [weak self] in await self?.prepareSessionForRunStart(tabID: $0, session: $1) },
            isMarkedActive: { [weak self] tabID in
                await MainActor.run { self?.tabsWithActiveAgentRun.contains(tabID) == true }
            },
            setMarkedActive: { [weak self] tabID, active in
                await MainActor.run { self?.setAgentRunActive(tabID, isActive: active) }
            },
            publishRunStart: { [weak self] tabID, identity in
                await self?.w25PublishRunStart(tabID: tabID, identity: identity)
            },
            clearMarkedActive: { [weak self] in await self?.setAgentRunActive($0, isActive: false) },
            initializeRunService: { [weak self] in await self?.w25InitializeRunService() }
        )
    }

    private func w25PublishRunStart(tabID: UUID, identity: ObjectIdentifier) {
        guard let session = sessions[tabID], ObjectIdentifier(session) == identity else { return }
        publishActiveAgentRunStartedAt(for: tabID, session: session)
    }

    private func w25InitializeRunService() async {
        _ = await w25_ensureRunService()
    }

    @discardableResult
    func submitUserTurn(
        text: String,
        tabID: UUID,
        codexAttemptID: UUID? = nil,
        steeredRun: AgentSessionRuntimeHost.W25MCPActiveDispatchWakeIdentity? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        isLocalComposerInput: Bool = true,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        scheduledProviderSwitchSubmission: ((Task<UserTurnSubmissionResult, Never>) -> Void)? = nil,
        waitingInstructionReceipt: ((AgentSessionLinkManagedSteerSink) -> Void)? = nil,
        stopFence: AgentRunStartStopFence? = nil
    ) async -> UserTurnSubmissionResult {
        let host = runtimeHost
        await modelSelectionTask?.value
        guard runtimeHost === host else { return .blocked(message: Self.staleComposerSubmitTargetMessage) }
        return await host.w25SubmitUserTurn(
            text: text, tabID: tabID, codexAttemptID: codexAttemptID, steeredRun: steeredRun,
            rawDraftText: rawDraftText, composerOrigin: composerOrigin, isLocalComposerInput: isLocalComposerInput,
            providerSwitchClaim: providerSwitchClaim, remoteAttachments: remoteAttachments, remoteInterviewFirst: remoteInterviewFirst,
            scheduledProviderSwitchSubmission: scheduledProviderSwitchSubmission, waitingInstructionReceipt: waitingInstructionReceipt, stopFence: stopFence, bridge: w25UserTurnBridge
        )
    }

    #if DEBUG
        func test_replaceSessionForDeferredHydration(tabID: UUID, with replacement: TabSession) async {
            precondition(replacement.tabID == tabID)
            await installRuntimeSessionAsync(replacement)
        }
    #endif

    @discardableResult
    func submitUserTurnAfterHydration(
        tabID: UUID,
        originalWriter: AgentSessionRuntimeStore.Writer,
        trimmedText: String,
        attachmentsToSend: [AgentFileAttachment],
        taggedFilesToSend: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        codexAttemptID: UUID? = nil,
        rawDraftText: String? = nil,
        composerOrigin: AgentUserInputOrigin? = nil,
        restorationSelectedWorkflow: AgentWorkflowDefinition? = nil,
        restorationSelectedWorkflowMutationGeneration: UInt64? = nil,
        stopFence: AgentRunStartStopFence,
        isLocalComposerInput: Bool = true,
        remoteInterviewFirst: Bool? = nil,
        providerSwitchClaim: AgentComposerSubmitClaim? = nil
    ) async -> UserTurnSubmissionResult {
        await runtimeHost.w25SubmitUserTurnAfterHydration(
            tabID: tabID, originalWriter: originalWriter, trimmedText: trimmedText,
            attachmentsToSend: attachmentsToSend, taggedFilesToSend: taggedFilesToSend, activeWorkflow: activeWorkflow,
            nativePreparedTurn: nativePreparedTurn, codexAttemptID: codexAttemptID, rawDraftText: rawDraftText,
            composerOrigin: composerOrigin, restorationSelectedWorkflow: restorationSelectedWorkflow, restorationSelectedWorkflowMutationGeneration: restorationSelectedWorkflowMutationGeneration,
            stopFence: stopFence, isLocalComposerInput: isLocalComposerInput, remoteInterviewFirst: remoteInterviewFirst,
            providerSwitchClaim: providerSwitchClaim, bridge: w25UserTurnBridge
        )
    }

    static func validatedSteeringOriginRunID(
        capturedRunID: UUID?,
        currentRunID: UUID?
    ) -> UUID? {
        guard let capturedRunID, capturedRunID == currentRunID else { return nil }
        return capturedRunID
    }

    static func shouldWakeParentAgentRunWaitersForActiveSubmit(
        selectedAgent: AgentProviderKind,
        codexCompactionInFlight: Bool
    ) -> Bool {
        selectedAgent != .codexExec || codexCompactionInFlight
    }

    #if DEBUG
        static func test_validatedSteeringOriginRunID(
            capturedRunID: UUID?,
            currentRunID: UUID?
        ) -> UUID? {
            validatedSteeringOriginRunID(
                capturedRunID: capturedRunID,
                currentRunID: currentRunID
            )
        }

        static func test_shouldWakeParentAgentRunWaitersForActiveSubmit(
            selectedAgent: AgentProviderKind,
            codexCompactionInFlight: Bool
        ) -> Bool {
            shouldWakeParentAgentRunWaitersForActiveSubmit(
                selectedAgent: selectedAgent,
                codexCompactionInFlight: codexCompactionInFlight
            )
        }
    #endif

    func removeUnconfirmedOptimisticCodexUserItem(
        session: TabSession,
        itemID: UUID,
        reason: String,
        scope: AgentSessionRuntimeStore.Scope
    ) async {
        await runtimeHost.w25RemoveUnconfirmedOptimisticCodexUserItem(
            session: session, itemID: itemID, reason: reason, originalScope: scope, log: { Self.steeringDebugLog($0) }
        )
    }
}
