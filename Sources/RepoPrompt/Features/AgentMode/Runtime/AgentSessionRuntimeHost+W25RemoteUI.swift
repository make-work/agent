import Combine
import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptRemoteProtocol
import RepoPromptSettingsCore

/// W25-4 runtime bridge for `@MainActor` UI, app-shell, deep-link, presence, spotlight, and remote
/// callers. Methods live in `Runtime/` extensions that inherit `AgentSessionRuntimeHost` /
/// `AgentSessionRuntimeStore` isolation (automatically flipping with W4) and cross the boundary
/// using only `Sendable` parameters and snapshots.
extension AgentSessionRuntimeHost {
    /// Process-shared skill catalog entries owned on the runtime isolation boundary so W4 flips
    /// ownership alongside `AgentSkillCatalog.Entries`.
    static let w25SharedSkillCatalogEntries = AgentSkillCatalog.Entries()

    /// Value-only workspace storage identity comparison safe to call from any actor.
    nonisolated static func w25SameWorkspaceStorage(
        _ lhs: any AgentSessionWorkspaceTarget,
        _ rhs: any AgentSessionWorkspaceTarget
    ) -> Bool {
        lhs.id == rhs.id && WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: lhs,
            root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL == WorkspaceSessionSidecarMigration.workspaceDirectory(
            for: rhs,
            root: AgentSessionDataService.defaultWorkspaceRootURL()
        ).standardizedFileURL
    }

    struct W25ComposerConfigurePreflight {
        let isActive: Bool
        let selections: [ACPModelParameterSelection]
        let transitionToken: AgentPersistentBindingTransitionToken
    }

    func w25RouteID() async -> Int {
        routeID
    }

    func w25ActiveSessionID(forTabID tabID: UUID) async -> UUID? {
        scope.sessions[tabID]?.activeAgentSessionID
    }

    func w25PrepareComposerConfigure(
        tabID: UUID,
        parameters: [ACPModelParameterSelection]
    ) async -> W25ComposerConfigurePreflight? {
        guard let session = scope.sessions[tabID] else { return nil }
        var selections = session.acpModelParameterSelections
        for update in parameters {
            selections.removeAll { $0.identity == update.identity }
            selections.append(update)
        }
        return W25ComposerConfigurePreflight(
            isActive: session.runState.isActive,
            selections: selections,
            transitionToken: session.persistentBindingTransitionToken()
        )
    }

    struct W25SessionHydrationState {
        let activeSessionID: UUID?
        let hasLoadedPersistedState: Bool
        let bindingTransitionInProgress: Bool
        let permitsBoundOperationAndSave: Bool
        let isInterruptedRestoration: Bool
    }

    func w25SessionHydrationState(forTabID tabID: UUID) async -> W25SessionHydrationState? {
        guard let session = scope.sessions[tabID] else { return nil }
        return W25SessionHydrationState(
            activeSessionID: session.activeAgentSessionID,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            isInterruptedRestoration: session.qualifiedRestorationReadiness.isInterrupted
        )
    }

    func w25SessionHydrationState(for session: AgentTabSession) async -> W25SessionHydrationState {
        W25SessionHydrationState(
            activeSessionID: session.activeAgentSessionID,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            isInterruptedRestoration: session.qualifiedRestorationReadiness.isInterrupted
        )
    }

    @AgentSessionActor
    private final class W25PresentedAgentNotificationTarget: AgentNotificationActionTarget {
        private let host: AgentSessionRuntimeHost
        private let approvalStore: ApplyEditsApprovalStore
        private let submitInstruction: @AgentSessionActor (UUID, String) -> Bool

        init(
            host: AgentSessionRuntimeHost,
            approvalStore: ApplyEditsApprovalStore,
            submitInstruction: @escaping @AgentSessionActor (UUID, String) -> Bool
        ) {
            self.host = host
            self.approvalStore = approvalStore
            self.submitInstruction = submitInstruction
        }

        func notificationSession(tabID: UUID) -> AgentTabSession? {
            host.w25NotificationSessionSync(tabID: tabID)
        }

        func notificationSessionIsMCPControlled(tabID: UUID) -> Bool {
            host.w25NotificationSessionIsMCPControlledSync(tabID: tabID)
        }

        func notificationSubmitApproval(tabID: UUID, requestID: UUID, decision: AgentApprovalDecision) -> Bool {
            host.w25NotificationSubmitApprovalSync(tabID: tabID, requestID: requestID, decision: decision, approvalStore: approvalStore)
        }

        func notificationDeclinePermissions(tabID: UUID, requestID: UUID) -> Bool {
            host.w25NotificationDeclinePermissionsSync(tabID: tabID, requestID: requestID, approvalStore: approvalStore)
        }

        func notificationSubmitAskUser(
            tabID: UUID,
            interactionID: UUID,
            draftsByQuestionID: [String: AgentAskUserDraft]
        ) throws -> Bool {
            try host.w25NotificationSubmitAskUserSync(
                tabID: tabID,
                interactionID: interactionID,
                draftsByQuestionID: draftsByQuestionID,
                approvalStore: approvalStore
            )
        }

        func notificationSkipAskUser(tabID: UUID, interactionID: UUID) -> Bool {
            host.w25NotificationSkipAskUserSync(tabID: tabID, interactionID: interactionID, approvalStore: approvalStore)
        }

        func notificationSubmitUserInput(tabID: UUID, requestID: UUID, answers: [String: [String]]) -> Bool {
            host.w25NotificationSubmitUserInputSync(tabID: tabID, requestID: requestID, answers: answers, approvalStore: approvalStore)
        }

        func notificationSubmitInstruction(tabID: UUID, text: String) -> Bool {
            submitInstruction(tabID, text)
        }
    }

    func w25DispatchPresentedNotificationAction(
        _ request: AgentNotificationActionRequest,
        preferences: NotificationPreferences,
        approvalStore: ApplyEditsApprovalStore,
        isTerminating: @escaping @Sendable () async -> Bool,
        reportFailedReply: @escaping @Sendable (String) async -> Void
    ) async -> AgentNotificationActionOutcome {
        if let session = scope.sessions[request.tabID] {
            scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        }
        let target = W25PresentedAgentNotificationTarget(
            host: self,
            approvalStore: approvalStore,
            submitInstruction: { [self] tabID, text in
                guard let sessionID = request.sessionID,
                      let command = w25_admittedCommand(sessionID: sessionID),
                      command.writer.session === scope.sessions[tabID] else { return false }
                return W25DetachedAgentNotificationTarget.submitInstruction(
                    command: command, host: self, text: text,
                    isTerminating: isTerminating, reportFailedReply: reportFailedReply
                )
            }
        )
        return returningRefusedReply(
            request, session: scope.sessions[request.tabID],
            outcome: AgentNotificationActionResolver.resolve(request, target: target, preferences: preferences)
        )
    }

    /// The user typed this text, so a refusal must not throw it away.
    private func returningRefusedReply(
        _ request: AgentNotificationActionRequest, session: AgentTabSession?, outcome: AgentNotificationActionOutcome
    ) -> AgentNotificationActionOutcome {
        guard outcome != .applied, let text = request.userText, let session, let sessionID = request.sessionID,
              w25ReturnReply(text, to: session, sessionID: sessionID) else { return outcome }
        return .replyReturned
    }

    /// False if the text is blank or the tab has no chat anymore.
    func w25ReturnReply(_ text: String, to session: AgentTabSession, sessionID: UUID) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              scope.sessions[session.tabID] === session, session.activeAgentSessionID != nil else { return false }
        w25ReturnComposerText(text, tabID: session.tabID, chatID: sessionID, message: "", ownsFiles: false)
        return true
    }

    func w25DispatchPresentedNotificationAction(
        _ request: AgentNotificationActionRequest,
        preferences: NotificationPreferences,
        target: any AgentNotificationActionTarget
    ) async -> AgentNotificationActionOutcome {
        if let session = scope.sessions[request.tabID] {
            scope.observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        }
        return AgentNotificationActionResolver.resolve(request, target: target, preferences: preferences)
    }

    func w25DispatchDetachedNotificationAction(
        _ request: AgentNotificationActionRequest,
        resolved: RemoteDetachedCanonicalHostResolver.ResolvedWriter,
        preferences: NotificationPreferences,
        isTerminating: @escaping @Sendable () async -> Bool,
        reportFailedReply: @escaping @Sendable (String) async -> Void
    ) async -> AgentNotificationActionOutcome {
        guard let target = W25DetachedAgentNotificationTarget(
            resolved,
            isTerminating: isTerminating,
            reportFailedReply: reportFailedReply
        ) else { return returningRefusedReply(request, session: resolved.session, outcome: .windowUnavailable) }
        resolved.writer.scope.observation.catchUpDerivedTranscriptIfNeeded(for: resolved.session, reason: .liveMutation)
        let outcome = AgentNotificationActionResolver.resolve(request, target: target, preferences: preferences)
        if outcome == .applied {
            resolved.writer.scope.mcp.handleObservedMCPStateChange(for: resolved.session)
        }
        return returningRefusedReply(request, session: resolved.session, outcome: outcome)
    }

    static func w25CurrentLiveTranscriptStateSync(
        for session: AgentTabSession
    ) -> (transcript: AgentTranscript, mutationRevision: UInt64) {
        if session.derivedTranscriptSyncState?.sourceItemsRevision != session.sourceItemsRevision,
           !session.items.isEmpty
        {
            AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
        }
        let combinedRevision = session.remoteTranscriptMutationRevision
            &+ UInt64(bitPattern: Int64(session.sourceItemsRevision))
        return (session.transcript, combinedRevision)
    }

    static func w25CurrentLiveTranscriptState(
        for session: AgentTabSession
    ) async -> (transcript: AgentTranscript, mutationRevision: UInt64) {
        w25CurrentLiveTranscriptStateSync(for: session)
    }

    static func w25MatchingLiveSession(
        entryID: UUID,
        tabID: UUID,
        liveByTabID: [UUID: AgentTabSession]
    ) async -> AgentTabSession? {
        guard let live = liveByTabID[tabID], live.activeAgentSessionID == entryID else {
            return nil
        }
        return live
    }

    static func w25RemotePendingInteractionSync(
        for session: AgentTabSession?,
        mcpRuntime: AgentSessionMCPRuntime
    ) -> RemoteInteractionSummary? {
        guard let session else { return nil }
        return AgentModeRemoteSessionQueryService.projectInteraction(
            mcpRuntime.mcpPendingInteraction(for: session),
            createdAt: session.lastActivityAt,
            supportsPlainApproval: session.pendingApproval?.supportsPlainApprove ?? true,
            macOnlyApprovalID: session.pendingWorktreeMergeReview?.id ?? session.pendingPermissionsRequest?.id,
            requiresLocalUserInput: session.pendingUserInputRequest?.questions.contains(where: \.isLegacyMCPToolApproval) == true
        )
    }

    static func w25RemoteLiveSessionSnapshotSync(
        for session: AgentTabSession,
        sessionID: UUID,
        workspaceID: UUID,
        mcpRuntime: AgentSessionMCPRuntime
    ) -> RemoteLiveSessionSnapshot {
        let liveState = w25CurrentLiveTranscriptStateSync(for: session)
        return RemoteLiveSessionSnapshot(
            sessionID: sessionID,
            tabID: session.tabID,
            workspaceID: workspaceID,
            ownerToken: .object(ObjectIdentifier(session)),
            parentSessionID: session.parentSessionID,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            originWorkflowID: session.originWorkflowID,
            originWorkflowDisplayName: session.originWorkflowDisplayName,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: session.selectedClaudeEffortRaw,
            runState: session.runState,
            runningStatusText: session.runningStatusText,
            waitingPrompt: session.waitingPrompt,
            lastActivityAt: session.lastActivityAt,
            activeAgentRunStartedAt: session.activeAgentRunStartedAt,
            lastRunStartedAt: session.lastRunStartedAt,
            hasWorktreeBindings: !session.worktreeBindings.isEmpty,
            hasActiveWorktreeMergeSummaries: !session.worktreeMergeOperations.activeWorktreeMergeSummaries.isEmpty,
            pendingInteraction: w25RemotePendingInteractionSync(for: session, mcpRuntime: mcpRuntime),
            transcript: liveState.transcript,
            transcriptMutationRevision: liveState.mutationRevision
        )
    }

    func w25RemoteLiveSessionSnapshot(
        for session: AgentTabSession,
        sessionID: UUID,
        workspaceID: UUID
    ) async -> RemoteLiveSessionSnapshot {
        Self.w25RemoteLiveSessionSnapshotSync(
            for: session,
            sessionID: sessionID,
            workspaceID: workspaceID,
            mcpRuntime: scope.mcp
        )
    }

    func w25RemoteLiveSessionSnapshots(
        workspaceID: UUID,
        chats: [(sessionID: UUID, tabID: UUID)]
    ) async -> [UUID: RemoteLiveSessionSnapshot] {
        var result: [UUID: RemoteLiveSessionSnapshot] = [:]
        for (sessionID, tabID) in chats {
            guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID else { continue }
            result[sessionID] = Self.w25RemoteLiveSessionSnapshotSync(
                for: session,
                sessionID: sessionID,
                workspaceID: workspaceID,
                mcpRuntime: scope.mcp
            )
        }
        return result
    }

    func w25TopLevelCodexSettingsControlsBinding() async -> AgentProviderControlsBinding {
        providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
    }

    struct W25LiveTranscriptReadResult {
        let tabID: UUID
        let transcript: AgentTranscript
        let mutationRevision: UInt64
        let ownerToken: RemoteTranscriptRevisionTracker.LiveOwnerToken
        let toolResults: [UUID: String]
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
        let selectedReasoningEffortRaw: String?
        let selectedClaudeEffortRaw: String?
        let modelAvailability: AgentModelCatalog.AvailabilityContext
    }

    func w25CapturePresentedTranscriptRead(
        sessionID: UUID,
        workspaceScope: UUID?
    ) async -> W25LiveTranscriptReadResult? {
        guard let liveSession = scope.sessions.values.first(where: { session in
            session.activeAgentSessionID == sessionID
                && (workspaceScope == nil || session.persistentSessionBindingIdentity?.workspaceID == workspaceScope)
        }) else { return nil }
        let liveState = Self.w25CurrentLiveTranscriptStateSync(for: liveSession)
        return W25LiveTranscriptReadResult(
            tabID: liveSession.tabID,
            transcript: liveState.transcript,
            mutationRevision: liveState.mutationRevision,
            ownerToken: .object(ObjectIdentifier(liveSession)),
            toolResults: liveSession.ephemeralToolResultPayloadByItemID,
            selectedAgent: liveSession.selectedAgent,
            selectedModelRaw: liveSession.selectedModelRaw,
            selectedReasoningEffortRaw: liveSession.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: liveSession.selectedClaudeEffortRaw,
            modelAvailability: workspaceActivation?.modelAvailability ?? .current
        )
    }

    func w25CaptureDetachedTranscriptRead(
        session liveSession: AgentTabSession
    ) async -> W25LiveTranscriptReadResult {
        let liveState = Self.w25CurrentLiveTranscriptStateSync(for: liveSession)
        return W25LiveTranscriptReadResult(
            tabID: liveSession.tabID,
            transcript: liveState.transcript,
            mutationRevision: liveState.mutationRevision,
            ownerToken: .object(ObjectIdentifier(liveSession)),
            toolResults: liveSession.ephemeralToolResultPayloadByItemID,
            selectedAgent: liveSession.selectedAgent,
            selectedModelRaw: liveSession.selectedModelRaw,
            selectedReasoningEffortRaw: liveSession.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: liveSession.selectedClaudeEffortRaw,
            modelAvailability: workspaceActivation?.modelAvailability ?? .current
        )
    }

    struct W25PresentedImageAttachmentResult {
        let session: AgentTabSession
        let attachment: AgentFileAttachment?
        let bindingWorkspaceID: UUID?
        let hasLoadedPersistedState: Bool
    }

    func w25FindPresentedImageAttachment(
        sessionID: UUID,
        workspaceScope: UUID?,
        request: RemoteImageAttachmentRequest
    ) async -> W25PresentedImageAttachmentResult? {
        guard let live = scope.sessions.values.first(where: { session in
            session.activeAgentSessionID == sessionID
                && (workspaceScope == nil || session.persistentSessionBindingIdentity?.workspaceID == workspaceScope)
        }) else { return nil }
        let transcript = Self.w25CurrentLiveTranscriptStateSync(for: live).transcript
        let attachment = WindowRemoteReadService.imageAttachment(in: transcript, request: request)
        return W25PresentedImageAttachmentResult(
            session: live,
            attachment: attachment,
            bindingWorkspaceID: live.persistentSessionBindingIdentity?.workspaceID,
            hasLoadedPersistedState: live.hasLoadedPersistedState
        )
    }

    struct W25DetachedImageReadResult {
        let attachment: AgentFileAttachment?
        let retainedRoot: URL?
        let workspaceDirectory: URL?
        let hasLoadedPersistedState: Bool
        let locationUnavailable: Bool
        let canRead: (@Sendable () async -> Bool)?
    }

    func w25PrepareDetachedImageRead(
        writer: AgentSessionRuntimeStore.Writer,
        request: RemoteImageAttachmentRequest
    ) async -> W25DetachedImageReadResult {
        let live = writer.session
        let transcript = Self.w25CurrentLiveTranscriptStateSync(for: live).transcript
        guard let attachment = WindowRemoteReadService.imageAttachment(in: transcript, request: request) else {
            return W25DetachedImageReadResult(
                attachment: nil,
                retainedRoot: nil,
                workspaceDirectory: nil,
                hasLoadedPersistedState: live.hasLoadedPersistedState,
                locationUnavailable: false,
                canRead: nil
            )
        }
        guard let configuration = writer.scope.attachments.configuration,
              let location = configuration.location(live)
        else {
            return W25DetachedImageReadResult(
                attachment: attachment,
                retainedRoot: nil,
                workspaceDirectory: nil,
                hasLoadedPersistedState: live.hasLoadedPersistedState,
                locationUnavailable: true,
                canRead: nil
            )
        }
        let sessionID = request.sessionID
        let canRead: @Sendable () async -> Bool = { [self, writer, configuration, location, live] in
            await w25CanReadDetachedImage(
                configuration: configuration,
                location: location,
                live: live,
                writer: writer,
                sessionID: sessionID
            )
        }
        return W25DetachedImageReadResult(
            attachment: attachment,
            retainedRoot: location.retainedRoot,
            workspaceDirectory: location.workspaceDirectory,
            hasLoadedPersistedState: live.hasLoadedPersistedState,
            locationUnavailable: false,
            canRead: canRead
        )
    }

    private func w25CanReadDetachedImage(
        configuration: AgentSessionAttachmentRuntime.Configuration,
        location: AgentSessionAttachmentLocation,
        live: AgentTabSession,
        writer: AgentSessionRuntimeStore.Writer,
        sessionID: UUID
    ) async -> Bool {
        guard await configuration.locationIsCurrent(location, live),
              AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: self)
        else { return false }
        return !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID)
    }

    struct W25DetachedSavedImageReadResult {
        let retainedRoot: URL?
        let isLocationCurrent: @Sendable () async -> Bool
    }

    func w25PrepareDetachedSavedImageRead(
        writer: AgentSessionRuntimeStore.Writer
    ) async -> W25DetachedSavedImageReadResult? {
        let session = writer.session
        guard let configuration = writer.scope.attachments.configuration,
              let location = configuration.location(session)
        else { return nil }
        return W25DetachedSavedImageReadResult(
            retainedRoot: location.retainedRoot,
            isLocationCurrent: { [self, configuration, location, session] in
                await w25IsAttachmentLocationCurrent(configuration: configuration, location: location, session: session)
            }
        )
    }

    private func w25IsAttachmentLocationCurrent(
        configuration: AgentSessionAttachmentRuntime.Configuration,
        location: AgentSessionAttachmentLocation,
        session: AgentTabSession
    ) async -> Bool {
        await configuration.locationIsCurrent(location, session)
    }

    func w25DetachedWorkspaceActivation() async -> AgentSessionHostWorkspaceActivation? {
        workspaceActivation
    }

    func w25OwnsWorkspaceActivation(
        _ activation: AgentSessionHostWorkspaceActivation,
        writer: AgentSessionRuntimeStore.Writer
    ) async -> Bool {
        workspaceActivation === activation
            && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: self)
    }

    func w25SelectedAgent(for session: AgentTabSession) async -> AgentProviderKind {
        session.selectedAgent
    }

    struct W25SessionAgentCheck {
        let activeSessionID: UUID?
        let selectedAgent: AgentProviderKind
    }

    func w25SessionAgentCheck(forTabID tabID: UUID) async -> W25SessionAgentCheck? {
        guard let session = scope.sessions[tabID] else { return nil }
        return W25SessionAgentCheck(
            activeSessionID: session.activeAgentSessionID,
            selectedAgent: session.selectedAgent
        )
    }

    struct W25ContinueRunPreflight {
        let isActiveOrWaitingInstruction: Bool
        let hasBlockingPendingInteraction: Bool
        let isControlledWriter: Bool
    }

    func w25ContinueRunPreflight(
        session: AgentTabSession,
        sessionID: UUID
    ) async -> W25ContinueRunPreflight {
        let pending = scope.mcp.mcpPendingInteraction(for: session)
        let isControlled = scope.mcp.controlledWriter(sessionID: sessionID)?.session === session
        return W25ContinueRunPreflight(
            isActiveOrWaitingInstruction: session.runState.isActive || session.instructionContinuation != nil,
            hasBlockingPendingInteraction: pending.map { $0.kind != .instruction } == true,
            isControlledWriter: isControlled
        )
    }

    func w25TabID(for session: AgentTabSession) async -> UUID {
        session.tabID
    }

    struct W25VoiceChatReadiness {
        let permitsBoundOperationAndSave: Bool
        let activeSessionID: UUID?
        let operationAdmissionFailureMessage: String?
    }

    func w25VoiceChatReadiness(forTabID tabID: UUID) async -> W25VoiceChatReadiness? {
        guard let session = scope.sessions[tabID] else { return nil }
        return W25VoiceChatReadiness(
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            activeSessionID: session.activeAgentSessionID,
            operationAdmissionFailureMessage: session.operationAdmissionFailureMessage
        )
    }

    func w25VoiceChatReadiness(for session: AgentTabSession) async -> W25VoiceChatReadiness {
        W25VoiceChatReadiness(
            permitsBoundOperationAndSave: session.permitsBoundOperationAndSave,
            activeSessionID: session.activeAgentSessionID,
            operationAdmissionFailureMessage: session.operationAdmissionFailureMessage
        )
    }

    struct W25RemoteRespondPreflight {
        let interactionKind: AgentRunMCPSnapshot.Interaction.Kind
        let summary: RemoteInteractionSummary?
        let userInputRequest: AgentRequestUserInputRequest?
    }

    func w25PrepareRemoteRespond(
        session: AgentTabSession,
        interactionID: UUID
    ) async -> W25RemoteRespondPreflight? {
        let exactApproval = session.pendingApproval(matching: interactionID)
        let interaction: AgentRunMCPSnapshot.Interaction? = if let exactApproval {
            scope.mcp.mcpApprovalInteraction(for: exactApproval, session: session)
        } else {
            scope.mcp.mcpPendingInteraction(for: session)
        }
        guard let interaction,
              interaction.id == interactionID,
              interaction.kind != .instruction
        else { return nil }
        let summary = AgentModeRemoteSessionQueryService.projectInteraction(
            interaction,
            createdAt: session.lastActivityAt,
            supportsPlainApproval: exactApproval?.supportsPlainApprove ?? session.pendingApproval?.supportsPlainApprove ?? true,
            macOnlyApprovalID: session.pendingWorktreeMergeReview?.id ?? session.pendingPermissionsRequest?.id,
            requiresLocalUserInput: session.pendingUserInputRequest?.questions.contains(where: \.isLegacyMCPToolApproval) == true
        )
        return W25RemoteRespondPreflight(
            interactionKind: interaction.kind,
            summary: summary,
            userInputRequest: session.pendingUserInputRequest
        )
    }

    func w25IsSessionRunActive(for session: AgentTabSession) async -> Bool {
        session.runState.isActive
    }

    func w25HasLiveSession(sessionID: UUID) async -> Bool {
        scope.sessions.values.contains { $0.activeAgentSessionID == sessionID }
    }

    func w25ContinueDetachedWriter(
        request: RemoteCommandRequest,
        writer: AgentSessionRuntimeStore.Writer,
        sessionID: UUID,
        message: String,
        files: [RemoteAttachmentUploads.File],
        authorizeDispatch: @escaping RemoteDispatchAuthorization,
        activeWindows: @escaping @MainActor @Sendable () -> [WindowState]?
    ) async throws -> RemoteCommandResponse {
        let session = writer.session
        guard let command = try? writer.admitCommand().get(),
              command.writer.session === session
        else {
            throw RemoteAgentControlServiceError.sessionNotFound
        }
        let stopFence = AgentRunStartStopFence(session: session)
        let workspaceID = writer.identity.workspaceID
        func isTargetCurrent() -> Bool {
            !Task.isCancelled
                && command.isCurrent
                && stopFence.permitsStart(of: session)
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: self)
        }
        /// Check the live grant last, without yielding between window lookup and authorization.
        @MainActor func authorizedWindows() throws -> [WindowState]? {
            let windows = activeWindows()
            try authorizeDispatch()
            return windows
        }
        func revalidate() async throws {
            try Task.checkCancellation()
            guard let windows = try await authorizedWindows(), isTargetCurrent(),
                  AgentSessionCarrierResolver.judge(
                      windows: windows, sessionID: sessionID, workspaceID: workspaceID, includeRuntimeOwners: false
                  ).agrees
            else {
                throw RemoteAgentControlServiceError.sessionNotFound
            }
            let pending = writer.scope.mcp.mcpPendingInteraction(for: session)
            if session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil
                || pending.map({ $0.kind != .instruction }) == true
            {
                throw RemoteAgentControlServiceError.commandRejected(
                    "Respond to the pending request or stop the run before sending another message."
                )
            }
        }
        try await revalidate()
        let isControlled = writer.scope.mcp.controlledWriter(sessionID: sessionID)?.session === session
        let dispatchText = isControlled ? message : AgentMCPResidentTaskEnvelope.frame(message)
        if session.runState.isActive || session.instructionContinuation != nil {
            if !files.isEmpty {
                throw RemoteAgentControlServiceError.commandRejected(
                    "Wait for the current run to finish before sending attachments."
                )
            }
            _ = try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                writer: writer,
                host: self,
                command: command,
                text: dispatchText,
                workflow: nil,
                isTargetCurrent: isTargetCurrent,
                revalidateTarget: revalidate
            )
        } else {
            let attachments: [AgentFileAttachment]
            var attachmentCheck: (config: AgentSessionAttachmentRuntime.Configuration, location: AgentSessionAttachmentLocation)?
            func revalidateIdle() async throws {
                if let check = attachmentCheck {
                    guard await check.config.locationIsCurrent(check.location, session) else {
                        throw RemoteAgentControlServiceError.sessionNotFound
                    }
                }
                try await revalidate()
            }
            if files.isEmpty {
                attachments = []
            } else {
                guard let config = writer.scope.attachments.configuration,
                      let location = config.location(session)
                else {
                    throw RemoteAgentControlServiceError.commandRejected("The Mac workspace cannot store attachments.")
                }
                attachmentCheck = (config, location)
                try await revalidateIdle()
                attachments = try await RemoteAttachmentUploads.prepareFiles(
                    files,
                    sessionID: sessionID,
                    workspaceDirectory: location.workspaceDirectory,
                    retainedRoot: location.retainedRoot
                )
                try await revalidateIdle()
                if session.runState.isActive || session.instructionContinuation != nil {
                    throw RemoteAgentControlServiceError.commandRejected(
                        "Wait for the current run to finish before sending attachments."
                    )
                }
            }
            _ = try await AgentMCPCanonicalSessionResolver.submitDetachedIdleInput(
                writer: writer,
                host: self,
                command: command,
                text: dispatchText,
                workflow: nil,
                attachments: attachments,
                resident: !isControlled,
                ownsPendingStart: false,
                isTargetCurrent: isTargetCurrent,
                revalidateTarget: revalidateIdle
            )
        }
        return RemoteCommandResponse(
            commandID: request.commandID,
            accepted: true,
            workspaceID: workspaceID.uuidString,
            sessionID: sessionID,
            runState: AgentModeRemoteSessionQueryService.mapRunState(session.runState),
            message: "Remote command accepted.",
            resolvedSelection: nil
        )
    }

    func w25RespondToDetachedWriter(
        request: RemoteCommandRequest,
        writer: AgentSessionRuntimeStore.Writer,
        sessionID: UUID,
        interactionID: UUID,
        authorizeDispatch: @escaping @Sendable () async throws -> Void
    ) async throws -> RemoteCommandResponse {
        let session = writer.session
        guard let interaction = writer.scope.mcp.mcpPendingInteraction(for: session),
              interaction.id == interactionID,
              interaction.kind != .instruction
        else {
            throw RemoteAgentControlServiceError.invalidInteractionID
        }
        let summary = AgentModeRemoteSessionQueryService.projectInteraction(
            interaction,
            createdAt: session.lastActivityAt,
            supportsPlainApproval: session.pendingApproval?.supportsPlainApprove ?? true,
            macOnlyApprovalID: session.pendingWorktreeMergeReview?.id ?? session.pendingPermissionsRequest?.id,
            requiresLocalUserInput: session.pendingUserInputRequest?.questions.contains(where: \.isLegacyMCPToolApproval) == true
        )
        if let reason = summary?.responseUnavailableReason {
            throw RemoteAgentControlServiceError.commandRejected(reason)
        }
        let payload: AgentMCPInteractionResponsePayload
        if let questionAnswers = request.questionAnswers {
            guard let questionnaire = summary?.questionnaire,
                  request.answers.isEmpty, request.secret == nil, request.message == nil, request.decision == nil
            else {
                throw RemoteAgentControlServiceError.commandRejected("The pending question does not accept these answers.")
            }
            payload = try WindowRemoteAgentControlService.questionResponsePayload(
                questionAnswers,
                questionnaire: questionnaire,
                userInput: interaction.kind == .userInput ? session.pendingUserInputRequest : nil
            )
        } else {
            guard (summary?.questionnaire?.questions.count ?? 0) <= 1 else {
                throw RemoteAgentControlServiceError.commandRejected("Answer every question before submitting.")
            }
            payload = try WindowRemoteAgentControlService.plainInteractionPayload(
                request,
                userInput: session.pendingUserInputRequest
            )
        }
        guard let interactions = writer.scope.installedInteractions,
              let command = try? writer.admitCommand().get(),
              command.writer.session === session
        else {
            throw RemoteAgentControlServiceError.sessionNotFound
        }
        try await authorizeDispatch()
        guard command.isCurrent,
              AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
              writer.scope.executableHost === self
        else {
            throw RemoteAgentControlServiceError.sessionNotFound
        }
        let resolution = try interactions.mcpPendingInteractionResolution(
            for: session, kind: interaction.kind, interactionID: interactionID, payload: payload
        )
        try WindowRemoteAgentControlService.requireRemoteInteractionResolution(resolution)
        try interactions.applyPendingInteractionResolution(resolution, command: command)
        writer.scope.mcp.handleObservedMCPStateChange(for: session)
        return RemoteCommandResponse(
            commandID: request.commandID,
            accepted: true,
            workspaceID: writer.identity.workspaceID.uuidString,
            sessionID: sessionID,
            runState: AgentModeRemoteSessionQueryService.mapRunState(session.runState),
            message: "Remote command accepted.",
            resolvedSelection: nil
        )
    }

    func w25CancelDetachedWriter(
        request: RemoteCommandRequest,
        writer: AgentSessionRuntimeStore.Writer,
        sessionID: UUID,
        authorizeDispatch: @escaping @Sendable () async throws -> Void
    ) async throws -> RemoteCommandResponse {
        let session = writer.session
        guard session.runState.isActive else {
            throw RemoteAgentControlServiceError.commandRejected(
                "The requested session has no active run to cancel."
            )
        }
        try await authorizeDispatch()
        guard AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
              writer.scope.executableHost === self,
              session.runState.isActive,
              let execution = writer.scope.execution
        else {
            throw RemoteAgentControlServiceError.commandRejected(
                "The run changed before cancellation could be applied."
            )
        }
        await execution.cancelRun(
            tabID: session.tabID,
            session: session,
            completion: .terminalPublished,
            origin: .explicitStop
        )
        return RemoteCommandResponse(
            commandID: request.commandID,
            accepted: true,
            workspaceID: writer.identity.workspaceID.uuidString,
            sessionID: sessionID,
            runState: AgentModeRemoteSessionQueryService.mapRunState(session.runState),
            message: "Remote command accepted.",
            resolvedSelection: nil
        )
    }
}

extension AgentSessionRuntimeStore.Scope {
    func w25RetireIdleProvider(of session: AgentTabSession) async {
        _ = await execution?.retireIdleProvider(of: session, in: self)
    }
}

/// Detached notification action target inheriting `AgentNotificationActionTarget`'s actor isolation
/// (`@MainActor` today, `@AgentSessionActor` after W4).
private final class W25DetachedAgentNotificationTarget: AgentNotificationActionTarget {
    private let writer: AgentSessionRuntimeStore.Writer
    private let host: AgentSessionRuntimeHost
    private let command: AgentSessionRuntimeStore.Command
    private let interactions: AgentSessionInteractionRuntime
    private let isTerminating: @Sendable () async -> Bool
    private let reportFailedReply: @Sendable (String) async -> Void

    init?(
        _ resolved: RemoteDetachedCanonicalHostResolver.ResolvedWriter,
        isTerminating: @escaping @Sendable () async -> Bool,
        reportFailedReply: @escaping @Sendable (String) async -> Void
    ) {
        guard let interactions = resolved.writer.scope.installedInteractions,
              let command = try? resolved.writer.admitCommand().get()
        else { return nil }
        writer = resolved.writer
        host = resolved.host
        self.command = command
        self.interactions = interactions
        self.isTerminating = isTerminating
        self.reportFailedReply = reportFailedReply
    }

    private var session: AgentTabSession {
        writer.session
    }

    func notificationSession(tabID: UUID) -> AgentTabSession? {
        session.tabID == tabID ? session : nil
    }

    func notificationSessionIsMCPControlled(tabID _: UUID) -> Bool {
        session.mcpControlContext != nil
    }

    func notificationSubmitApproval(tabID _: UUID, requestID: UUID, decision: AgentApprovalDecision) -> Bool {
        interactions.submitApprovalDecision(command: command, requestID: requestID, decision: decision)
    }

    func notificationDeclinePermissions(tabID _: UUID, requestID: UUID) -> Bool {
        interactions.submitPermissionsDecision(command: command, requestID: requestID, decision: .decline)
    }

    func notificationSubmitAskUser(
        tabID _: UUID,
        interactionID: UUID,
        draftsByQuestionID: [String: AgentAskUserDraft]
    ) throws -> Bool {
        try interactions.submitAskUserResponse(
            command: command, interactionID: interactionID, draftsByQuestionID: draftsByQuestionID
        )
    }

    func notificationSkipAskUser(tabID _: UUID, interactionID: UUID) -> Bool {
        interactions.skipAskUser(command: command, interactionID: interactionID)
    }

    func notificationSubmitUserInput(tabID _: UUID, requestID: UUID, answers: [String: [String]]) -> Bool {
        interactions.submitUserInputResponse(
            command: command,
            requestID: requestID,
            response: AgentRequestUserInputResponse(answersByQuestionID: answers)
        )
    }

    private static func pendingInteractionID(for session: AgentTabSession) -> UUID? {
        if let request = session.pendingCodexHookReview { return request.id }
        if let review = session.pendingApplyEditsReview { return review.id }
        if let review = session.pendingWorktreeMergeReview { return review.id }
        if let approval = session.pendingApproval { return approval.id }
        if let request = session.pendingPermissionsRequest { return request.id }
        if let request = session.pendingMCPElicitationRequest { return request.id }
        if let request = session.pendingUserInputRequest { return request.id }
        if let pending = session.pendingAskUser { return pending.interaction.id }
        if session.runState == .waitingForUser,
           session.instructionContinuation != nil,
           let waitID = session.instructionWaitID
        {
            return waitID
        }
        return nil
    }

    func notificationSubmitInstruction(tabID _: UUID, text: String) -> Bool {
        Self.submitInstruction(
            command: command, host: host, text: text,
            isTerminating: isTerminating, reportFailedReply: reportFailedReply
        )
    }

    /// Both window and background replies retain the writer admitted by the synchronous resolver.
    static func submitInstruction(
        command: AgentSessionRuntimeStore.Command, host: AgentSessionRuntimeHost, text: String,
        isTerminating: @escaping @Sendable () async -> Bool,
        reportFailedReply: @escaping @Sendable (String) async -> Void
    ) -> Bool {
        let writer = command.writer
        let session = writer.session
        let instructionID = pendingInteractionID(for: session)
        let turnMarker = AgentNotificationTurnMarker.make(from: session)
        let stopFence = AgentRunStartStopFence(session: session)
        func isCurrent() -> Bool {
            command.isCurrent && stopFence.permitsStart(of: session)
                && AgentMCPCanonicalSessionResolver.isCurrentCanonicalHost(writer, host: host)
        }
        func revalidate() async throws {
            guard await !isTerminating(), isCurrent() else { throw CancellationError() }
        }
        Task {
            var rowID: UUID?
            do {
                if let instructionID {
                    _ = try await AgentMCPCanonicalSessionResolver.submitDetachedActiveInput(
                        writer: writer, host: host, command: command, text: text, workflow: nil,
                        // The background reply owns its text until delivery or withdrawal. The
                        // tool timeout could otherwise settle the sink while the row is provisional.
                        expectedInstructionID: instructionID, outcomeTimeout: nil, noteAppended: { rowID = $0 },
                        isTargetCurrent: isCurrent, revalidateTarget: revalidate
                    )
                } else {
                    _ = try await AgentMCPCanonicalSessionResolver.submitDetachedIdleInput(
                        writer: writer, host: host, command: command, text: text, workflow: nil,
                        resident: true, ownsPendingStart: false,
                        appendIsCurrent: {
                            isCurrent() && !session.runState.isActive && pendingInteractionID(for: session) == nil
                                && AgentNotificationTurnMarker.make(from: session) == turnMarker
                        },
                        noteAppended: { rowID = $0 },
                        isTargetCurrent: isCurrent, revalidateTarget: revalidate
                    )
                }
            } catch {
                // While its row is in the chat, the reply is saved there and the agent may have it.
                let isInChat = session.items.contains { $0.id == rowID }
                let isReturned = !isInChat && host.w25ReturnReply(text, to: session, sessionID: writer.identity.sessionID)
                await reportFailedReply(
                    isReturned ? DetachedAgentNotificationTarget.returnedReplyMessage : DetachedAgentNotificationTarget.unconfirmedReplyMessage
                )
            }
        }
        return true
    }
}

extension AgentSessionRuntimeStore {
    private static var w25Subscriptions: [UUID: AnyCancellable] = [:]

    static func w25CancelSubscription(_ token: UUID) async {
        w25Subscriptions.removeValue(forKey: token)?.cancel()
    }

    static func w25CancelSubscriptions(_ tokens: [UUID]) async {
        for token in tokens {
            w25Subscriptions.removeValue(forKey: token)?.cancel()
        }
    }

    func w25ObserveWriterRunStateChanges() async -> AsyncStream<Set<UUID>> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<Set<UUID>>.makeStream()
        Self.w25Subscriptions[token] = writerRunStateChanges.sink { ids in
            continuation.yield(ids)
        }
        continuation.onTermination = { _ in
            Task { await AgentSessionRuntimeStore.w25CancelSubscription(token) }
        }
        return stream
    }

    func w25ObserveWriterInvalidations() async -> AsyncStream<UUID> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<UUID>.makeStream()
        Self.w25Subscriptions[token] = writerInvalidations.sink { id in
            continuation.yield(id)
        }
        continuation.onTermination = { _ in
            Task { await AgentSessionRuntimeStore.w25CancelSubscription(token) }
        }
        return stream
    }

    struct W25RetireTarget {
        let session: AgentTabSession
        let scope: AgentSessionRuntimeStore.Scope
    }

    func w25SessionsUsingDisabledFeatures(
        _ disabledFeatures: Set<OptionalFeature>,
        windowScopes: [AgentSessionRuntimeStore.Scope]
    ) async -> [W25RetireTarget] {
        var seen: Set<UUID> = []
        var scopesToScan: [AgentSessionRuntimeStore.Scope] = []
        for scope in windowScopes where seen.insert(scope.id).inserted {
            scopesToScan.append(scope)
        }
        for host in retainedExecutionHosts where seen.insert(host.scope.id).inserted {
            scopesToScan.append(host.scope)
        }
        var results: [W25RetireTarget] = []
        for scope in scopesToScan {
            for session in scope.sessions.values {
                if let feature = session.selectedAgent.optionalFeature, disabledFeatures.contains(feature) {
                    results.append(.init(session: session, scope: scope))
                }
            }
        }
        return results
    }

    func w25WriterSessionsUsingDisabledFeatures(
        sessionIDs: Set<UUID>,
        disabledFeatures: Set<OptionalFeature>
    ) async -> [W25RetireTarget] {
        var results: [W25RetireTarget] = []
        for id in sessionIDs {
            guard case let .unique(writer) = resolveWriter(sessionID: id),
                  let feature = writer.session.selectedAgent.optionalFeature,
                  disabledFeatures.contains(feature)
            else { continue }
            results.append(.init(session: writer.session, scope: writer.scope))
        }
        return results
    }

    func w25CanListSelfConfigureWake(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        runID: UUID,
        fallbackScope: AgentSessionRuntimeStore.Scope?
    ) async -> Bool {
        let session: AgentTabSession? = if case let .unique(writer) = resolveWriter(
            sessionID: endpoint.sessionID,
            expectedWorkspaceID: endpoint.workspaceID
        ),
            writer.scope.executableHost?.isCanonicalIndependentHost == true,
            writer.scope.executableHost?.routeID == endpoint.windowID,
            writer.scope.linkExecution != nil
        {
            writer.scope.sessions[endpoint.tabID]
        } else if let fallbackScope {
            fallbackScope.sessions[endpoint.tabID]
        } else {
            nil
        }
        guard let session,
              session.runID == runID,
              session.activeAgentSessionID == endpoint.sessionID,
              session.bindingTransitionGeneration == endpoint.bindingTransitionGeneration
        else { return false }
        return session.parentSessionID == nil
    }

    func w25RetainedExecutionHosts() async -> [AgentSessionRuntimeHost] {
        retainedExecutionHosts
    }

    struct W25FinalShutdownPlan {
        let retainedHostIDs: Set<ObjectIdentifier>
        let hostShutdown: Task<Void, Never>
    }

    func w25BeginFinalShutdownOfRetainedHosts() async -> W25FinalShutdownPlan {
        var seenHosts: Set<ObjectIdentifier> = []
        let retainedHosts = (retainedExecutionHosts + retainedDrains.compactMap(\.scope.executableHost)).filter {
            seenHosts.insert(ObjectIdentifier($0)).inserted
        }
        let retainedHostIDs = Set(retainedHosts.map(ObjectIdentifier.init))
        var seenDrains: Set<ObjectIdentifier> = []
        let hostDrains = (retainedHosts.map { $0.beginFinalShutdown() } + retainedDrains).filter {
            seenDrains.insert(ObjectIdentifier($0)).inserted
        }
        let hostShutdown = Task { _ = await AgentSessionHostDrainRuntime.shutdown(hostDrains) }
        return W25FinalShutdownPlan(retainedHostIDs: retainedHostIDs, hostShutdown: hostShutdown)
    }

    func w25FinishRetainedDrainSavesForQuit() async {
        let saves = retainedDrains.map { drain in
            Task { await drain.scope.persistence.finishSavesForQuit() }
        }
        for save in saves {
            await save.value
        }
    }

    struct W25SpotlightSessionRequest {
        let sessionID: UUID
        let agreedTabID: UUID
        var candidates: [Int: (scope: Scope, prepared: (any PreparedAgentSessionRuntimeRegistry)?)]
    }

    struct W25SpotlightSessionRuntimeFacts {
        let isPermanentlyDeleted: Bool
        let writer: SpotlightSessionCaptureFacts.WriterState
        let uniqueWriterOwnerWindowID: Int?
        let allowsColdIndexingByWindowID: [Int: Bool]
        var preparedWindowIDs: Set<Int> = []
    }

    static func w25SpotlightWriterState(
        from resolution: AgentSessionRuntimeStore.WriterResolution
    ) -> SpotlightSessionCaptureFacts.WriterState {
        switch resolution {
        case .unavailable(.absent): .absent
        case .unavailable(.unscopedBinding): .unavailableUnscopedBinding
        case .unavailable(.bindingTransition): .unavailableBindingTransition
        case .conflicting: .conflicting
        case let .unique(writer):
            .unique(
                scopeID: writer.identity.scopeID,
                incarnationID: writer.identity.incarnationID,
                workspaceID: writer.identity.workspaceID,
                tabID: writer.session.tabID,
                permitsBoundOperationAndSave: writer.session.permitsBoundOperationAndSave
            )
        }
    }

    func w25CaptureSpotlightRuntimeFacts(
        requests: [W25SpotlightSessionRequest],
        deletionRegistry: AgentSessionDeletionRegistry
    ) async -> [UUID: W25SpotlightSessionRuntimeFacts] {
        var results: [UUID: W25SpotlightSessionRuntimeFacts] = [:]
        results.reserveCapacity(requests.count)
        for req in requests {
            let sid = req.sessionID
            if deletionRegistry.isPermanentlyDeleted(sessionID: sid) {
                results[sid] = W25SpotlightSessionRuntimeFacts(
                    isPermanentlyDeleted: true,
                    writer: .absent,
                    uniqueWriterOwnerWindowID: nil,
                    allowsColdIndexingByWindowID: [:]
                )
                continue
            }
            let resolution = resolveWriter(sessionID: sid)
            var ownerWindowID: Int?
            var allowsColdByWindowID: [Int: Bool] = [:]
            var preparedWindowIDs = Set<Int>()
            for (windowID, candidate) in req.candidates {
                if candidate.prepared?.hasPreparedRuntime(sid) == true { preparedWindowIDs.insert(windowID) }
                let local = candidate.scope.sessions[req.agreedTabID]
                if case let .unique(writer) = resolution, local === writer.session {
                    ownerWindowID = windowID
                }
                allowsColdByWindowID[windowID] = local.map {
                    !$0.bindingTransitionInProgress
                        && !$0.hasLoadedPersistedState
                        && ($0.activeAgentSessionID == nil || $0.activeAgentSessionID == sid)
                } ?? true
            }
            results[sid] = W25SpotlightSessionRuntimeFacts(
                isPermanentlyDeleted: false,
                writer: Self.w25SpotlightWriterState(from: resolution),
                uniqueWriterOwnerWindowID: ownerWindowID,
                allowsColdIndexingByWindowID: allowsColdByWindowID,
                preparedWindowIDs: preparedWindowIDs
            )
        }
        return results
    }

    struct W25SpotlightDeletionRegistration {
        let tokenBySessionID: [UUID: UUID]
        let writerStateBySessionID: [UUID: SpotlightSessionCaptureFacts.WriterState]
    }

    func w25RegisterSpotlightDeletionObservations(
        sessionIDs: Set<UUID>,
        deletionRegistry: AgentSessionDeletionRegistry,
        onDeletion: @escaping @Sendable (UUID) -> Void
    ) async -> W25SpotlightDeletionRegistration {
        var tokens: [UUID: UUID] = [:]
        var states: [UUID: SpotlightSessionCaptureFacts.WriterState] = [:]
        for sid in sessionIDs {
            let token = UUID()
            Self.w25Subscriptions[token] = deletionRegistry.observeDeletion(of: sid) {
                onDeletion(sid)
            }
            tokens[sid] = token
            states[sid] = Self.w25SpotlightWriterState(from: resolveWriter(sessionID: sid))
        }
        return W25SpotlightDeletionRegistration(
            tokenBySessionID: tokens,
            writerStateBySessionID: states
        )
    }

    func w25SpotlightWriterStates(
        for sessionIDs: Set<UUID>
    ) async -> [UUID: SpotlightSessionCaptureFacts.WriterState] {
        var states: [UUID: SpotlightSessionCaptureFacts.WriterState] = [:]
        states.reserveCapacity(sessionIDs.count)
        for sid in sessionIDs {
            states[sid] = Self.w25SpotlightWriterState(from: resolveWriter(sessionID: sid))
        }
        return states
    }

    func w25ResolveOperatorPresenceCarriers(
        for sessionIDs: Set<UUID>, includingRetained: Bool
    ) -> [UUID: W25OperatorPresenceResolution] {
        var ids = sessionIDs
        if includingRetained {
            for host in retainedExecutionHosts {
                ids.formUnion(host.scope.sessions.values.compactMap(\.activeAgentSessionID))
            }
        }
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, w25ResolveOperatorPresenceCarrier(sessionID: $0)) })
    }

    func w25UniqueWriterIdentity(for sessionID: UUID) async -> AgentSessionRuntimeStore.WriterIdentity? {
        guard case let .unique(writer) = resolveWriter(sessionID: sessionID) else { return nil }
        return writer.identity
    }

    struct W25OperatorPresenceCarrierSnapshot {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let endpoint: DomainAgentSessionLinkEndpointIdentity
        let runtime: AgentSessionLinkExecutionRuntime
        let sessionIdentity: ObjectIdentifier
        let initialMonitorProps: AgentMonitorPillProps?
        let initialProjectTabs: [UUID]
        let openTab: @Sendable () async -> (isOpen: Bool, revision: UInt64)?
        let stillCarriesOpenTab: @Sendable (UInt64) async -> Bool
        let projectTabs: @Sendable () async -> [UUID]
    }

    enum W25OperatorPresenceResolution {
        case live(W25OperatorPresenceCarrierSnapshot)
        case suspended
        case gone
    }

    private func w25ResolveOperatorPresenceCarrier(sessionID: UUID) -> W25OperatorPresenceResolution {
        switch resolveWriter(sessionID: sessionID) {
        case .unavailable(.bindingTransition):
            return .suspended
        case .conflicting, .unavailable:
            return .gone
        case let .unique(writer):
            guard writer.session.parentSessionID == nil, writer.session.hasLoadedPersistedState,
                  OperatorPresenceCoordinator.supportsAgentKind(writer.session.selectedAgent)
            else {
                return .gone
            }
            let tabID = writer.session.tabID
            guard let activation = writer.currentCanonicalHost?.workspaceActivation,
                  let runtime = writer.scope.linkExecution,
                  runtime.commands.isAvailable(),
                  let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: tabID),
                  runtime.admit(endpoint: endpoint) != nil
            else {
                return .suspended
            }
            let props = runtime.scope?.presentation.monitorProps(for: endpoint)
            let sessionIdentity = ObjectIdentifier(writer.session)
            let project = activation.workspaceLease?.snapshot.document.metadata
            let initialProjectTabs = (project?.activeContextID.map { [$0] } ?? [])
                + (project?.contexts.map(\.identity.contextID) ?? [])
            return .live(W25OperatorPresenceCarrierSnapshot(
                writer: writer.identity,
                endpoint: endpoint,
                runtime: runtime,
                sessionIdentity: sessionIdentity,
                initialMonitorProps: props,
                initialProjectTabs: initialProjectTabs,
                openTab: { [weak activation] in
                    await activation?.w25AgentCarrierPlacement(workspaceID: endpoint.workspaceID, tabID: tabID, sessionID: sessionID)
                },
                stillCarriesOpenTab: { [weak activation] revision in
                    await activation?.w25StillCarriesOpenTab(tabID: tabID, sessionID: sessionID, provenAt: revision) ?? false
                },
                projectTabs: { [weak activation] in
                    await activation?.w25ProjectTabs() ?? []
                }
            ))
        }
    }

    enum W25SpotlightPreHydrationDecision {
        case proceed
        case stale
        case unavailable
        case ambiguous
    }

    func w25EvaluateSpotlightPreHydration(
        sessionID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        targetScope: AgentSessionRuntimeStore.Scope,
        otherScopes: [AgentSessionRuntimeStore.Scope]
    ) async -> W25SpotlightPreHydrationDecision {
        switch resolveWriter(sessionID: sessionID) {
        case .unavailable(.absent):
            if let existing = targetScope.sessions[tabID] {
                guard !existing.bindingTransitionInProgress,
                      !existing.hasLoadedPersistedState,
                      existing.activeAgentSessionID == nil || existing.activeAgentSessionID == sessionID
                else { return .unavailable }
            }
            return .proceed
        case let .unique(writer):
            guard writer.identity.workspaceID == workspaceID,
                  writer.session.tabID == tabID,
                  targetScope.sessions[tabID] === writer.session,
                  !writer.session.hasLoadedPersistedState
            else {
                if targetScope.sessions[tabID] !== writer.session {
                    return .stale
                }
                return .unavailable
            }
            return .proceed
        case .unavailable(.unscopedBinding):
            guard let local = targetScope.sessions[tabID],
                  local.activeAgentSessionID == sessionID,
                  !local.hasLoadedPersistedState,
                  !local.bindingTransitionInProgress,
                  !otherScopes.contains(where: { !$0.liveSessionTabIDs(for: sessionID).isEmpty })
            else { return .unavailable }
            return .proceed
        case .unavailable(.bindingTransition):
            return .unavailable
        case .conflicting:
            return .ambiguous
        }
    }

    func w25EvaluateSpotlightHydrationCurrent(
        sessionID: UUID,
        workspaceID: UUID,
        tabID: UUID,
        targetScope: AgentSessionRuntimeStore.Scope,
        otherScopes: [AgentSessionRuntimeStore.Scope]
    ) async -> Bool {
        switch resolveWriter(sessionID: sessionID) {
        case .unavailable(.absent):
            return true
        case let .unique(writer):
            return writer.identity.workspaceID == workspaceID
                && writer.session.tabID == tabID
                && targetScope.sessions[tabID] === writer.session
        case .unavailable(.bindingTransition):
            guard let local = targetScope.sessions[tabID],
                  local.activeAgentSessionID == sessionID,
                  local.bindingTransitionInProgress,
                  local.persistentSessionBindingIdentity?.workspaceID == workspaceID,
                  !otherScopes.contains(where: { !$0.liveSessionTabIDs(for: sessionID).isEmpty })
            else { return false }
            return true
        case .unavailable(.unscopedBinding):
            guard let local = targetScope.sessions[tabID],
                  local.activeAgentSessionID == sessionID,
                  !local.hasLoadedPersistedState,
                  !local.bindingTransitionInProgress,
                  !otherScopes.contains(where: { !$0.liveSessionTabIDs(for: sessionID).isEmpty })
            else { return false }
            return true
        case .conflicting:
            return false
        }
    }

    /// Whether a listed chat is running or waiting for input. Runs exist only in loaded chats,
    /// so this looks up a saved chat only for each active run.
    func w25RemoteHasActiveRun(
        windows: [(scope: Scope, index: [UUID: AgentSessionIndexEntry])],
        detached: [RemoteDetachedCanonicalHostResolver.ResolvedWriter]
    ) async -> Bool {
        detached.contains { $0.session.runState.isActive } || windows.contains { scope, index in
            scope.sessions.values.contains { session in
                guard session.runState.isActive, let sessionID = session.activeAgentSessionID else { return false }
                return index[sessionID]?.tabID == session.tabID
            }
        }
    }

    func w25ObserveDetachedSessionChanges(session: AgentTabSession) async -> AsyncStream<Void> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        Self.w25Subscriptions[token] = session.stateChangeSignal
            .merge(with: session.monitorReadinessChangePublisher)
            .sink { _ in
                continuation.yield(())
            }
        continuation.onTermination = { _ in
            Task { await AgentSessionRuntimeStore.w25CancelSubscription(token) }
        }
        return stream
    }

    private static func w25MakeResolvedDetachedWriter(
        writer: AgentSessionRuntimeStore.Writer,
        host: AgentSessionRuntimeHost
    ) -> RemoteDetachedCanonicalHostResolver.ResolvedWriter {
        let session = writer.session
        let activation = host.workspaceActivation
        let metadata = activation?.workspaceLease?.snapshot.document.metadata
        let displayName: String = {
            if let executor = host.scope.linkExecution,
               let endpoint = executor.agentSessionLinkObserverEndpoint(tabID: session.tabID),
               let oversightTitle = activation?.oversightTitle(for: endpoint),
               !oversightTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return oversightTitle
            }
            return AgentMCPCanonicalSessionResolver.displayName(for: writer)
        }()
        return RemoteDetachedCanonicalHostResolver.ResolvedWriter(
            writer: writer,
            host: host,
            session: session,
            sessionID: writer.identity.sessionID,
            workspaceID: writer.identity.workspaceID,
            tabID: session.tabID,
            parentSessionID: session.parentSessionID,
            lastActivityAt: session.lastActivityAt,
            activeAgentRunStartedAt: session.activeAgentRunStartedAt,
            ownerIdentity: ObjectIdentifier(session),
            resolvedDisplayName: displayName,
            modelAvailability: activation?.modelAvailability ?? .current,
            oversightWorkspaceName: activation?.oversightWorkspaceName,
            oversightPrimaryRoot: activation?.oversightPrimaryRoot,
            workspaceMetadataIsEphemeral: metadata?.isEphemeral ?? true,
            workspaceMetadataName: metadata?.name,
            workspaceMetadataPrimaryRoot: metadata?.repoPaths.first,
            workspaceMetadataLastUsed: metadata?.lastUsed,
            workspaceMetadataSupportsPresentation: metadata.map {
                !$0.isSystemWorkspace && $0.consolidatedIntoWorkspaceID == nil
            } ?? false
        )
    }

    func w25ResolveDetachedWriters(windows: [WindowState]) -> [RemoteDetachedCanonicalHostResolver.ResolvedWriter] {
        var candidates: [RemoteDetachedCanonicalHostResolver.ResolvedWriter] = []
        var seen: Set<UUID> = []
        for host in retainedExecutionHosts {
            guard host.route.identity.kind == .independent,
                  !host.route.isClosing,
                  !host.scope.isRetiring,
                  let activation = host.workspaceActivation,
                  activation.isCurrent,
                  activation.owns(scope: host.scope, route: host.route),
                  !host.scope.sessions.values.contains(where: { host.scope.presentation.hasPresenter(for: $0) })
            else { continue }
            for session in host.scope.sessions.values {
                guard let sessionID = session.activeAgentSessionID,
                      !seen.contains(sessionID),
                      case let .unique(writer) = resolveWriter(sessionID: sessionID),
                      writer.scope === host.scope,
                      writer.session === session,
                      AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer)
                else { continue }
                seen.insert(sessionID)
                candidates.append(Self.w25MakeResolvedDetachedWriter(writer: writer, host: host))
            }
        }
        guard !windows.isEmpty, !candidates.isEmpty else { return candidates }
        let census = AgentSessionCarrierResolver.capture(windows: windows, sessionIDs: Set(candidates.map(\.sessionID)))
        guard census.isCurrent() else { return [] }
        return candidates.filter { candidate in
            !census.ambiguousSessionIDs.contains(candidate.sessionID)
                && census.affectedWorkspaceIDs(for: candidate.sessionID).allSatisfy { $0 == candidate.workspaceID }
        }
    }

    func w25ResolveDetachedWriter(
        sessionID: UUID,
        expectedWorkspaceID: UUID?,
        windows: [WindowState]
    ) -> RemoteDetachedCanonicalHostResolver.LookupResult {
        switch resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) {
        case .conflicting:
            return .conflicting
        case .unavailable:
            return .absent
        case let .unique(writer):
            guard AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer),
                  let host = writer.scope.executableHost
            else { return .absent }
            guard AgentSessionCarrierResolver.judge(
                windows: windows, sessionID: sessionID, workspaceID: writer.identity.workspaceID, includeRuntimeOwners: false
            ).agrees else { return .conflicting }
            return .found(Self.w25MakeResolvedDetachedWriter(writer: writer, host: host))
        }
    }

    func w25LiveSessionIDs(in scopes: [AgentSessionRuntimeStore.Scope]) async -> Set<UUID> {
        Set(scopes.flatMap { $0.sessions.values.compactMap(\.activeAgentSessionID) })
    }

    func w25IsWriterAbsent(sessionID: UUID) async -> Bool {
        if case .unavailable(.absent) = resolveWriter(sessionID: sessionID) {
            return true
        }
        return false
    }

    func w25DetachedHistoryEntries(
        for writers: [RemoteDetachedCanonicalHostResolver.ResolvedWriter],
        workspaceScope: UUID?,
        workspaceID: UUID?
    ) async -> [RemoteHistoryEntry] {
        writers.compactMap { detached in
            if let workspaceScope, detached.workspaceID != workspaceScope { return nil }
            if let workspaceID, detached.workspaceID != workspaceID { return nil }
            let session = detached.session
            return RemoteHistoryEntry(
                id: detached.sessionID,
                workspaceID: detached.workspaceID.uuidString,
                sessionName: RemoteDetachedCanonicalHostResolver.displayName(for: detached),
                lastActivityAt: max(session.lastActivityAt, session.activeAgentRunStartedAt ?? .distantPast),
                turnCount: session.transcriptProjectionCounts.canonicalVisibleRowCount,
                runState: AgentModeRemoteSessionQueryService.mapRunState(session.runState)
            )
        }
    }

    func w25HasActiveRetainedCodexRun() async -> Bool {
        retainedExecutionHosts
            .filter { !$0.route.isClosing && !$0.scope.isRetiring }
            .contains { host in
                host.scope.sessions.values.contains { $0.selectedAgent == .codexExec && $0.runState.isActive }
            }
    }

    func w25VoiceOwningScopeID(
        sessionID: UUID,
        workspaceID: UUID,
        windowScopes: [AgentSessionRuntimeStore.Scope]
    ) async -> UUID? {
        if case let .unique(writer) = resolveWriter(
            sessionID: sessionID, expectedWorkspaceID: workspaceID
        ), writer.isCurrent,
        windowScopes.contains(where: { $0 === writer.scope }) {
            return writer.scope.id
        }
        return windowScopes.first(where: { scope in
            scope.sessions.values.contains { $0.activeAgentSessionID == sessionID }
        })?.id
    }

    struct W25WriterLocation {
        let workspaceID: UUID
        let scopeID: UUID
    }

    func w25CurrentWriterLocation(
        sessionID: UUID,
        expectedWorkspaceID: UUID?
    ) async -> W25WriterLocation? {
        guard case let .unique(writer) = resolveWriter(
            sessionID: sessionID,
            expectedWorkspaceID: expectedWorkspaceID
        ), writer.isCurrent else { return nil }
        return W25WriterLocation(workspaceID: writer.identity.workspaceID, scopeID: writer.scope.id)
    }
}

extension AgentSessionHostWorkspaceActivation {
    func w25AgentCarrierPlacement(
        workspaceID: UUID,
        tabID: UUID,
        sessionID: UUID
    ) async -> (isOpen: Bool, revision: UInt64)? {
        await authority.agentCarrierPlacement(
            .init(workspaceID: workspaceID, contextID: tabID),
            sessionID: sessionID
        ).map { ($0.placement == .openTab, $0.workspaceRevision) }
    }

    func w25StillCarriesOpenTab(tabID: UUID, sessionID: UUID, provenAt revision: UInt64) async -> Bool {
        stillCarriesOpenTab(tabID: tabID, sessionID: sessionID, provenAt: revision)
    }

    func w25ProjectTabs() async -> [UUID] {
        let project = workspaceLease?.snapshot.document.metadata
        return (project?.activeContextID.map { [$0] } ?? []) + (project?.contexts.map(\.identity.contextID) ?? [])
    }
}

extension AgentSessionLinkExecutionRuntime {
    func w25MonitorProps(for endpoint: DomainAgentSessionLinkEndpointIdentity) async -> AgentMonitorPillProps? {
        scope?.presentation.monitorProps(for: endpoint)
    }

    func w25ObserveOccupancy(tabID: UUID) async -> AsyncStream<Void> {
        let token = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        if let session = sessions[tabID] {
            let cancellable = session.monitorReadinessChangePublisher
                .merge(with: session.operatorPresenceOccupancySignal)
                .sink { _ in
                    continuation.yield(())
                }
            AgentSessionRuntimeStore.w25StoreSubscription(cancellable, for: token)
            continuation.onTermination = { _ in
                Task { await AgentSessionRuntimeStore.w25CancelSubscription(token) }
            }
        } else {
            continuation.finish()
        }
        return stream
    }

    func operatorPresence(for session: TabSession, dispatchID: AgentSessionLinkPromptDispatchID) -> OperatorPresenceState? {
        guard commands.isAvailable(), !dispatchID.isHeadlessRun, session.parentSessionID == nil,
              session.hasLoadedPersistedState, sessions[session.tabID] === session,
              let sessionID = session.activeAgentSessionID else { return nil }
        if let customOwner = customOperatorPresenceOwner {
            return customOwner()?.sample(sessionID: sessionID, tabID: session.tabID)
        }
        return operatorPresenceValue(sessionID, session.tabID)
    }

    private func operatorAnnouncementIsUnblocked(_ session: TabSession) -> Bool {
        !session.hasLinkedWakeDraft && !session.isComposerSubmissionInFlight
            && session.oversight.pendingAutoWake == nil && !session.oversight.autoWakeReevaluationOwed
            && !session.mcpFollowUpRunPending && session.waitingPrompt == nil
            && session.codexFallbackQueue.isEmpty && session.codexFallbackDispatchInFlight == nil
            && agentSessionLinkPeriodicPreparationIsUnblocked(session)
    }

    /// An announcement must never be the turn that tries to recover a disconnected Codex thread.
    private func operatorAnnouncementIsReady(_ session: TabSession) -> Bool {
        session.parentSessionID == nil && session.hasLoadedPersistedState && session.permitsBoundOperationAndSave
            && OperatorPresenceCoordinator.supportsAgentKind(session.selectedAgent)
            && session.pendingHandoff.providerSwitchDelivery == nil
            && (session.selectedAgent != .codexExec || (
                session.codexController?.hasActiveThread == true && !session.codexNeedsReconnect
                    && codexCoordinator?.compactedCodexThread(for: session) == nil
                    && codexCoordinator?.contextWindowRequiresReconnect(session) != true
            ))
    }

    func operatorAnnouncementIsIdle(_ endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard commands.isAvailable(), let session = admit(endpoint: endpoint)?.writer.session,
              operatorAnnouncementIsReady(session) else { return false }
        return operatorAnnouncementIsUnblocked(session) && session.activeRunOwnership == nil
            && agentSessionLinkAutoWakeRoute(session) == .idleFollowUp && Self.agentSessionLinkPeriodicWakeSessionIsIdle(session)
    }

    private struct W25PendingAnnouncementState {
        let command: AgentSessionRuntimeStore.Command
        let agent: AgentProviderKind
        let stop: AgentRunStartStopFence
        let options: AgentDirectRunStartOptions
        let recorder: AgentRunStartOutcomeRecorder
        let observation: AgentRunDispatchObservation
        let stillCurrent: MainRead<Bool>
        var attempt: AgentRunOwnership?
    }

    private final class W25AnnouncementDeliveryHandle: Sendable {
        let token: UUID

        init(token: UUID) {
            self.token = token
        }

        deinit {
            let token = self.token
            Task { await AgentSessionLinkExecutionRuntime.w25DiscardPendingAnnouncement(token: token) }
        }
    }

    private static var w25PendingAnnouncements: [UUID: W25PendingAnnouncementState] = [:]

    private static func w25DiscardPendingAnnouncement(token: UUID) async {
        w25PendingAnnouncements.removeValue(forKey: token)
    }

    /// Checks idleness now; `deliver` launches. A nil observation means nothing was admitted.
    func beginOperatorAnnouncement(
        _ event: OperatorPresenceAnnouncement,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        observation existingObservation: AgentRunDispatchObservation? = nil,
        revalidate: @escaping @Sendable () async -> Bool = { true },
        stillCurrent: @escaping MainRead<Bool>
    ) -> (AgentRunDispatchObservation?, deliver: @Sendable () async -> String) {
        guard commands.isAvailable(), let command = admit(endpoint: endpoint), stillCurrent() else { return (nil, { "stale" }) }
        let session = command.writer.session
        let agent = session.selectedAgent
        guard operatorAnnouncementIsReady(session) else {
            return (nil, { "unavailable" })
        }
        let stop = AgentRunStartStopFence(session: session)
        let token = UUID()
        var placement: AgentSessionLinkHostMarkerPlacement?
        let observation = existingObservation ?? AgentRunDispatchObservation(announcement: event)
        observation.setOnDispatch { [weak self] in
            // A late confirmation may record history, but only on the binding that sent it.
            guard let self, let placement, sessions[endpoint.tabID] === session,
                  agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint else { return }
            session.appendOperatorPresenceReceipt(event, placement: placement)
            requestUIRefresh(tabID: endpoint.tabID, urgent: true)
            scheduleSave(for: session)
        }
        func current() -> Bool {
            !Task.isCancelled && !observation.isWithdrawn && command.isCurrent && stillCurrent() && session.selectedAgent == agent
                && stop.permitsStart(of: session) && operatorAnnouncementIsReady(session)
        }
        /// Before ownership transfers, repeat both idle gates. After transfer only our own
        /// active attempt is allowed; new composer work, interactions and wakes still win.
        func ready() -> Bool {
            guard current() else { return false }
            guard let attempt = Self.w25PendingAnnouncements[token]?.attempt else {
                return operatorAnnouncementIsIdle(endpoint)
            }
            return operatorAnnouncementIsUnblocked(session) && session.isCurrentRunAttemptForCurrentBinding(attempt)
        }
        guard ready() else { return (nil, current() ? { "busy" } : { "stale" }) }
        placement = session.reserveHostMarkerPlacement()
        let options = AgentDirectRunStartOptions(
            skipsSlashExpansion: true, ignoresPendingHandoff: true, stopFence: stop,
            externalInputFence: AgentDispatchFence(isOperatorAnnouncement: true, ready, revalidate: revalidate)
        )
        let recorder = AgentRunStartOutcomeRecorder(allowsStartup: ready, attemptStarted: {
            Self.w25PendingAnnouncements[token]?.attempt = $0
        })
        recorder.dispatchObservation = observation
        Self.w25PendingAnnouncements[token] = W25PendingAnnouncementState(
            command: command,
            agent: agent,
            stop: stop,
            options: options,
            recorder: recorder,
            observation: observation,
            stillCurrent: stillCurrent,
            attempt: nil
        )
        let handle = W25AnnouncementDeliveryHandle(token: token)
        return (observation, { [weak self, handle] in
            await self?.w25DeliverOperatorAnnouncement(token: handle.token) ?? "stale"
        })
    }

    func w25BeginOperatorAnnouncement(
        _ event: OperatorPresenceAnnouncement,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        observation: AgentRunDispatchObservation? = nil,
        revalidate: @escaping @Sendable () async -> Bool,
        stillCurrent: @escaping @Sendable () -> Bool
    ) async -> (AgentRunDispatchObservation?, deliver: @Sendable () async -> String) {
        beginOperatorAnnouncement(
            event,
            endpoint: endpoint,
            observation: observation,
            revalidate: revalidate,
            stillCurrent: { stillCurrent() }
        )
    }

    private func w25DeliverOperatorAnnouncement(token: UUID) async -> String {
        guard let state = Self.w25PendingAnnouncements[token] else { return "stale" }
        defer { Self.w25PendingAnnouncements.removeValue(forKey: token) }
        let session = state.command.writer.session
        func isCurrent() -> Bool {
            !Task.isCancelled && !state.observation.isWithdrawn && state.command.isCurrent && state.stillCurrent()
                && session.selectedAgent == state.agent && state.stop.permitsStart(of: session)
                && operatorAnnouncementIsReady(session)
        }
        guard state.recorder.allowsStartup() else { return isCurrent() ? "unavailable" : "stale" }
        let native = await startAgentRun(
            command: state.command, initialMessage: "", directStartOptions: state.options,
            startOutcome: state.recorder, providerSwitchPreparation: nil
        )
        let hasAttempt = Self.w25PendingAnnouncements[token]?.attempt != nil
        if native != nil {
            state.observation.finish()
        } else if !state.recorder.outcome.didStart || !hasAttempt {
            return isCurrent() ? "unavailable" : "stale"
        }
        switch await state.observation.outcome() {
        case .dispatched: return "started"
        case .unconfirmed: return "unconfirmed"
        case .queued, .notAttempted: return isCurrent() ? "unavailable" : "stale"
        }
    }
}

private extension AgentSessionRuntimeStore {
    static func w25StoreSubscription(_ cancellable: AnyCancellable, for token: UUID) {
        w25Subscriptions[token] = cancellable
    }
}
