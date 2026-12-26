import Combine
import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptShared

// MARK: - Runtime-Actor Peer Composer Receipt (W25-6)

/// Runtime-actor peer composer receipt conforming to `AgentPeerComposerInput`.
/// Inherits `AgentPeerComposerInput`'s global-actor isolation without storing live main-actor views.
final class AgentWindowSessionPeerInput: AgentPeerComposerInput {
    let id = UUID()
    let text: String
    private let identity: AgentSessionRuntimeStore.WriterIdentity
    private let tabID: UUID
    private let turn: AgentSharedTurnTarget
    private let gate: AgentW25MainSelectionGate
    private var consumed = false
    private var restored = false

    init(
        identity: AgentSessionRuntimeStore.WriterIdentity,
        tabID: UUID,
        text: String,
        turn: AgentSharedTurnTarget,
        gate: AgentW25MainSelectionGate
    ) {
        self.identity = identity
        self.tabID = tabID
        self.text = text
        self.turn = turn
        self.gate = gate
    }

    func isCurrent(for session: AgentTabSession) -> Bool {
        guard !Task.isCancelled, !restored, !consumed, gate.isCurrentOnMain else { return false }
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            workspaceID: identity.workspaceID, sessionID: identity.sessionID
        ),
            writer.identity == identity,
            writer.binding.tabID == tabID,
            writer.currentCanonicalHost != nil,
            writer.session === session
        else { return false }
        return turn.permitsSubmission(to: session)
    }

    func accepted() {
        guard !restored, !consumed else { return }
        consumed = true
        gate.notifyAccepted()
    }

    func restore() -> Bool {
        guard !restored else { return true }
        restored = true
        guard !gate.isClosedOrTerminating else { return false }
        guard consumed else { return true }
        gate.notifyRestore(text)
        return true
    }
}

struct AgentW25SharedSendPrepared {
    let peerInput: AgentWindowSessionPeerInput
    let turn: AgentSharedTurnTarget
}

// MARK: - Provider Binding Service Async Helper

extension AgentModeProviderBindingService {
    func w25BumpRevision(for providerID: AgentProviderBindingID) async {
        bumpRevision(for: providerID)
    }
}

// MARK: - Session Value Snapshot Builders (Runtime Actor)

extension AgentTabSession {
    func w25UsesSubagentPermissionPolicy() -> Bool {
        parentSessionID != nil || mcpControlContext != nil || isMCPOriginated
    }

    func w25StatusPillsSessionSnapshot() -> AgentStatusPillsSessionSnapshot {
        AgentStatusPillsSessionSnapshot(
            tabID: tabID, sessionIdentity: ObjectIdentifier(self),
            activeAgentSessionID: activeAgentSessionID, activeRunID: runID,
            persistentSessionBindingIdentity: persistentSessionBindingIdentity,
            selectedWorkflow: selectedWorkflow, selectedAgent: selectedAgent,
            runState: runState, autoEditEnabled: autoEditEnabled,
            hasLoadedPersistedState: hasLoadedPersistedState,
            operationAdmissionFailureMessage: operationAdmissionFailureMessage,
            codexContextWindowSelection: codexContextWindowSelection,
            permitsBoundOperationAndSave: permitsBoundOperationAndSave,
            periodicIdleWakeEnabled: oversight.periodicIdleWakeEnabled,
            periodicIdleWakeRequiresOversight: oversight.periodicIdleWakeRequiresOversight,
            periodicIdleWakeIntervalSeconds: oversight.periodicIdleWakeIntervalSeconds,
            isPreparingInitialWorktree: isPreparingInitialWorktree,
            pendingInitialStartLocation: pendingInitialStartLocation,
            executionLocationFailure: pendingHandoff.executionLocationFailure,
            defersProviderLockUntilSend: pendingHandoff.defersProviderLockUntilSend,
            hasPendingHandoffPayload: pendingHandoff.hasPayload,
            hasSentFirstMessage: hasSentFirstMessage,
            hasWorktreeBindings: !worktreeBindings.isEmpty,
            isChangingExecutionLocation: isChangingExecutionLocation,
            isMCPControlledOrOriginated: mcpControlContext != nil || isMCPOriginated,
            parentSessionID: parentSessionID,
            hasEmptyIdleExecutionLocation: hasEmptyIdleExecutionLocation
        )
    }

    func w25SidebarLiveSessionSnapshot() -> AgentSidebarLiveSessionSnapshot {
        AgentSidebarLiveSessionSnapshot(
            tabID: tabID, activeAgentSessionID: activeAgentSessionID,
            hasLoadedPersistedState: hasLoadedPersistedState,
            parentSessionID: parentSessionID,
            createdByOverseerSessionID: createdByOverseerSessionID,
            hasItems: !items.isEmpty, hasTranscriptTurns: !transcript.turns.isEmpty,
            runState: runState, lastActivityAt: lastActivityAt,
            lastUserMessageAt: lastUserMessageAt,
            lastUserInteractionDate: AgentTranscriptIO.lastUserInteractionDate(in: items),
            worktreeBindingSummaries: worktreeBindings.worktreeBindingSummaries,
            hasWorktreeMergeOperations: !worktreeMergeOperations.isEmpty,
            worktreeMergeAttention: AgentWorktreeMergeBlockerSelector.sidebarAttention(in: worktreeMergeOperations),
            isUnsentForegroundDraft: localConversationOrigin == .foregroundDraft
        )
    }

    func w25TranscriptSessionFacts() -> AgentW25TranscriptSessionFacts {
        AgentW25TranscriptSessionFacts(
            tabID: tabID, sessionIdentity: ObjectIdentifier(self),
            activeAgentSessionID: activeAgentSessionID,
            persistentSessionBindingIdentity: persistentSessionBindingIdentity,
            bindingTransitionGeneration: bindingTransitionGeneration,
            restorationBindingToken: currentRestorationBindingToken,
            hasLoadedPersistedState: hasLoadedPersistedState,
            bindingTransitionInProgress: bindingTransitionInProgress,
            sourceItemsRevision: sourceItemsRevision,
            archivedTranscriptSnapshot: archivedTranscriptSnapshot,
            qualifiedRestorationReadiness: qualifiedRestorationReadiness,
            localConversationOrigin: localConversationOrigin,
            hasSentFirstMessage: hasSentFirstMessage,
            isComposerStartPending: isComposerStartPending,
            runState: runState, hasBindingBlockingInteraction: hasBindingBlockingInteraction,
            displayMaskRevision: quietLedger.displayMaskRevision,
            hiddenSourceIDs: quietLedger.hiddenSourceIDs,
            terminalCommitInProgress: terminalCommitInProgress,
            shouldDeferQuietDisplayForTerminalCommit: shouldDeferQuietDisplayForTerminalCommit,
            archivedTranscriptSnapshotRevision: uiState.archivedTranscriptSnapshotRevision,
            quietDisplayCacheInvalidationRevision: uiState.quietDisplayCacheInvalidationRevision,
            transcriptAutoFollowArmingState: transcriptAutoFollowArmingState,
            restorationRecoveryNotice: restorationRecoveryNotice
        )
    }
}

// MARK: - Runtime Store Shared Transcript & Interaction Helpers

extension AgentSessionRuntimeStore {
    static func w25MakeRunningSessionSnapshot(_ writer: Writer) -> AgentRunningSessionTranscript.Snapshot {
        let session = writer.session
        let working = AgentTranscriptProjectionBuilder.appendingRequests(
            of: AgentSessionTranscriptRuntime.unbuiltRequestTurns(for: session),
            to: session.workingTranscriptProjection
        )
        let archive = session.archivedTranscriptSnapshot
        let hidden = session.quietLedger.hiddenSourceIDs
        let host = writer.currentCanonicalHost
        let activation = host?.workspaceActivation
        let modelDisplayName = AgentModelCatalog.displayName(
            for: session.selectedModelRaw,
            agentKind: session.selectedAgent,
            availability: activation?.modelAvailability ?? .current,
            includeEffortSuffix: false
        )
        let isRetained = activation?.retainedCarrierSessionID == writer.identity.sessionID
        let canHandOff: Bool = if isRetained {
            host != nil && host?.retainedControlRegistration == nil
                && session.mcpControlContext == nil
                && writer.scope.settlement(for: session).canJoinHostDrain
        } else {
            writer.hasDetachedCanonicalHost
        }
        let runningStatus = session.runningStatusText?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentRunningSessionTranscript.Snapshot(
            archivedRows: w25DisplayRows(archive.rows, blocks: archive.blocks, anchors: archive.rowAnchorIndex, hidden: hidden),
            workingRows: w25DisplayRows(working.workingRows, blocks: working.workingBlocks, anchors: working.rowAnchorIndex, hidden: hidden),
            runState: session.runState,
            runningStatusText: runningStatus?.isEmpty == false ? runningStatus : nil,
            selectedAgent: session.selectedAgent,
            providerDisplayName: session.selectedAgent.displayName,
            modelDisplayName: modelDisplayName,
            effortDisplayName: w25EffortLabel(for: session),
            turn: AgentSharedTurnTarget(session),
            isStopping: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            isMCPControlled: session.mcpControlContext != nil || host?.retainedControlRegistration != nil,
            canHandOffToLocalTab: canHandOff,
            pendingInteraction: w25PendingInteraction(for: session, interactions: writer.scope.installedInteractions)
        )
    }

    private static func w25EffortLabel(for session: AgentTabSession) -> String? {
        if session.selectedAgent.usesClaudeTooling {
            let raw = session.selectedClaudeEffortRaw ?? session.selectedReasoningEffortRaw
            if let parsed = ClaudeCodeEffortLevel.parse(raw) { return parsed.displayName }
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
        }
        let raw = session.selectedReasoningEffortRaw
        if let parsed = CodexReasoningEffort.parse(raw) { return parsed.displayName }
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed?.capitalized : nil
    }

    private static func w25PendingInteraction(
        for session: AgentTabSession,
        interactions: AgentSessionInteractionRuntime?
    ) -> AgentRunningSessionTranscript.PendingInteraction? {
        if let request = session.pendingCodexHookReview {
            return .codexHookReview(request, isStrictModeEnabled: interactions?.isCodexHookApprovalStrictModeEnabled(for: session) ?? true)
        }
        if let review = session.pendingApplyEditsReview { return .applyEditsReview(review) }
        if let mergeReview = session.pendingWorktreeMergeReview { return .worktreeMergeReview(mergeReview) }
        if let approval = session.pendingApproval {
            let allowsRemembered: Bool = if session.permissionProfile != .mcpSafeDefaults,
                                            let decision = approval.rememberedDecision
            {
                AgentSessionInteractionRuntime.allowsApprovalDecision(
                    decision, request: approval, session: session, rememberExplicitSessionApproval: true
                )
            } else {
                false
            }
            return .approval(approval, allowsRememberedDecision: allowsRemembered)
        }
        if let request = session.pendingPermissionsRequest { return .permissions(request) }
        if let request = session.pendingMCPElicitationRequest { return .mcpElicitation(request) }
        if let request = session.pendingUserInputRequest {
            return .userInput(request, allowsRememberedDecision: session.codexControllerFeatureState?.computerUseEnabled != true)
        }
        if let pendingAskUser = session.pendingAskUser { return .askUser(pendingAskUser) }
        return nil
    }

    private static func w25DisplayRows(
        _ rows: [AgentChatItem], blocks: [AgentTranscriptRenderBlock],
        anchors: [UUID: AgentTranscriptAnchor], hidden: Set<UUID>
    ) -> [AgentChatItem] {
        guard !hidden.isEmpty else { return rows }
        let presentation = AgentTranscriptPresentationSnapshot(visibleBlocks: blocks, visibleRows: rows, rowAnchorIndex: anchors)
        return AgentTranscriptProjectionBuilder.maskForLocalDisplay(
            presentation, archivedBlocks: [], hiddenSourceIDs: hidden
        ).presentation.visibleRows
    }

    private static func w25ResolveUniqueWriter(identity: WriterIdentity) -> Writer? {
        guard case let .unique(writer) = shared.resolveWriter(workspaceID: identity.workspaceID, sessionID: identity.sessionID),
              writer.identity == identity
        else { return nil }
        return writer
    }

    static func w25EvaluateRunningTranscript(
        identity: WriterIdentity,
        requiresAuthority: Bool,
        isWindowHidden: Bool,
        hasExistingSnapshot: Bool
    ) async -> AgentW25RunningTranscriptRefreshState {
        guard !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: identity.sessionID),
              let writer = w25ResolveUniqueWriter(identity: identity)
        else { return .init(disposition: .released) }
        let detached = writer.hasDetachedCanonicalHost
        let session = writer.session
        if session.terminalCommitInProgress {
            return .init(disposition: .updated(isDetached: detached, isLoading: !hasExistingSnapshot, snapshot: nil, clearsSnapshot: false, notifyUpdated: false))
        }
        let readiness = session.qualifiedRestorationReadiness
        guard session.hasLoadedPersistedState, !requiresAuthority || readiness.isAuthoritative else {
            let loading: Bool = if case .failedBeforeConfiguration = readiness.creationState?.phase {
                false
            } else {
                !readiness.isInterrupted && readiness.terminalFailure == nil
            }
            return .init(disposition: .updated(isDetached: detached, isLoading: loading, snapshot: nil, clearsSnapshot: true, notifyUpdated: false))
        }
        if isWindowHidden, hasExistingSnapshot, session.runState.isActive {
            return .init(disposition: .updated(isDetached: detached, isLoading: false, snapshot: nil, clearsSnapshot: false, notifyUpdated: false))
        }
        return .init(disposition: .updated(isDetached: detached, isLoading: false, snapshot: w25MakeRunningSessionSnapshot(writer), clearsSnapshot: false, notifyUpdated: true))
    }

    static func w25ObserveRunningTranscriptSignals(identity: WriterIdentity) async -> AsyncStream<AgentW25RunningTranscriptSignal> {
        let (stream, continuation) = AsyncStream<AgentW25RunningTranscriptSignal>.makeStream(bufferingPolicy: .bufferingNewest(16))
        guard let writer = w25ResolveUniqueWriter(identity: identity) else {
            continuation.yield(.deleted)
            continuation.finish()
            return stream
        }
        let transcriptStream = writer.scope.presentation.observeTranscriptChanges(for: writer.session)
        let membershipStream = writer.scope.store.observeWriterRunStateChanges()
        let driverTask = Task {
            let deletionToken = AgentSessionDeletionRegistry.shared.observeDeletion(of: identity.sessionID) {
                continuation.yield(.deleted)
            }
            defer {
                deletionToken.cancel()
                continuation.finish()
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in transcriptStream {
                        guard !Task.isCancelled else { break }
                        continuation.yield(.changed)
                    }
                }
                group.addTask {
                    for await changed in membershipStream {
                        guard !Task.isCancelled else { break }
                        if changed.contains(identity.sessionID) { continuation.yield(.changed) }
                    }
                }
                await group.waitForAll()
            }
        }
        continuation.onTermination = { _ in driverTask.cancel() }
        return stream
    }

    static func w25PrepareSharedSend(
        identity: WriterIdentity, tabID: UUID, expected: AgentSharedTurnTarget?,
        text: String, gate: AgentW25MainSelectionGate
    ) async -> AgentW25SharedSendPrepared? {
        guard !Task.isCancelled,
              let writer = w25ResolveUniqueWriter(identity: identity),
              writer.binding.tabID == tabID, writer.currentCanonicalHost != nil,
              writer.session.hasLoadedPersistedState, !writer.session.terminalCommitInProgress
        else { return nil }
        let turn = AgentSharedTurnTarget(writer.session)
        guard expected == nil || expected == turn else { return nil }
        return AgentW25SharedSendPrepared(
            peerInput: AgentWindowSessionPeerInput(identity: identity, tabID: tabID, text: text, turn: turn, gate: gate),
            turn: turn
        )
    }

    static func w25FinishSharedSend(identity: WriterIdentity, peerInput: AgentWindowSessionPeerInput, submitted: Bool) async {
        if submitted { peerInput.accepted(); return }
        if let writer = w25ResolveUniqueWriter(identity: identity) {
            writer.scope.drafts.returnToPeer(peerInput, for: writer.session)
        }
    }

    static func w25MatchesCancelTarget(identity: WriterIdentity, tabID: UUID, target: AgentRunCancelTarget) async -> Bool {
        guard !Task.isCancelled, let writer = w25ResolveUniqueWriter(identity: identity),
              writer.binding.tabID == tabID, writer.currentCanonicalHost != nil
        else { return false }
        return AgentSharedTurnTarget(writer.session).cancellation == target
    }

    private static func w25AdmitInteractionContext(
        identity: WriterIdentity, tabID: UUID
    ) -> (command: Command, runtime: AgentSessionInteractionRuntime)? {
        guard !Task.isCancelled, let writer = w25ResolveUniqueWriter(identity: identity),
              writer.binding.tabID == tabID, writer.currentCanonicalHost != nil,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: identity.sessionID),
              let runtime = writer.scope.installedInteractions,
              let command = try? writer.admitCommand().get()
        else { return nil }
        return (command, runtime)
    }

    static func w25SubmitCodexHookReviewDecision(identity: WriterIdentity, tabID: UUID, requestID: UUID, decision: AgentCodexHookReviewDecision) async throws {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { throw AgentCodexHookReviewResolutionError.staleWriter }
        try await context.runtime.submitCodexHookReviewDecision(command: context.command, requestID: requestID, decision: decision)
    }

    static func w25SubmitApplyEditsReviewDecision(identity: WriterIdentity, tabID: UUID, reviewID: UUID, decision: ApplyEditsReviewDecision) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        await context.runtime.submitApplyEditsReviewDecision(command: context.command, reviewID: reviewID, decision: decision)
    }

    static func w25SubmitWorktreeMergeReviewDecision(identity: WriterIdentity, tabID: UUID, reviewID: UUID, decision: WorktreeMergeReviewDecision) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.submitWorktreeMergeReviewDecision(command: context.command, reviewID: reviewID, decision: decision)
    }

    static func w25SubmitApprovalDecision(identity: WriterIdentity, tabID: UUID, requestID: UUID, decision: AgentApprovalDecision) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.submitApprovalDecision(command: context.command, requestID: requestID, decision: decision, rememberExplicitSessionApproval: true)
    }

    static func w25SubmitPermissionsDecision(identity: WriterIdentity, tabID: UUID, requestID: UUID, decision: AgentApprovalDecision) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.submitPermissionsDecision(command: context.command, requestID: requestID, decision: decision)
    }

    static func w25SubmitMCPElicitationResponse(identity: WriterIdentity, tabID: UUID, requestID: UUID, response: AgentMCPElicitationResponse) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.submitMCPElicitationResponse(command: context.command, requestID: requestID, response: response)
    }

    static func w25SubmitUserInputResponse(identity: WriterIdentity, tabID: UUID, requestID: UUID, response: AgentRequestUserInputResponse) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.submitUserInputResponse(command: context.command, requestID: requestID, response: response)
    }

    static func w25UpdateAskUserDraft(
        identity: WriterIdentity, tabID: UUID, interactionID: UUID, questionID: String, draft: AgentAskUserDraft
    ) async -> AgentAskUserPendingState? {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID),
              context.runtime.updateAskUserDraft(command: context.command, interactionID: interactionID, questionID: questionID, draft: draft)
        else { return nil }
        return context.command.writer.session.pendingAskUser
    }

    static func w25UpdateAskUserQuestionIndex(
        identity: WriterIdentity, tabID: UUID, interactionID: UUID, index: Int
    ) async -> AgentAskUserPendingState? {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID),
              context.runtime.updateAskUserQuestionIndex(command: context.command, interactionID: interactionID, index: index)
        else { return nil }
        return context.command.writer.session.pendingAskUser
    }

    static func w25ResolveAskUserResponse(identity: WriterIdentity, tabID: UUID, interactionID: UUID, skipAll: Bool) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        if skipAll {
            context.runtime.skipAskUser(command: context.command, interactionID: interactionID)
        } else {
            _ = try? context.runtime.resolveAskUserResponse(command: context.command, interactionID: interactionID, skipAll: false)
        }
    }

    static func w25NoteAskUserCardActivity(identity: WriterIdentity, tabID: UUID, interactionID: UUID) async {
        guard let context = w25AdmitInteractionContext(identity: identity, tabID: tabID) else { return }
        context.runtime.noteAskUserCardActivity(command: context.command, interactionID: interactionID)
    }

    static func w25HasDetachedCanonicalHost(identity: WriterIdentity, tabID: UUID) async -> Bool {
        guard let writer = w25ResolveUniqueWriter(identity: identity), writer.binding.tabID == tabID else { return false }
        return writer.hasDetachedCanonicalHost
    }

    static func w25ReleaseRetainedHostForVisit(
        identity: WriterIdentity, tabID: UUID, sessionID: UUID,
        preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    ) async -> Bool {
        guard let writer = w25ResolveUniqueWriter(identity: identity) else { return true }
        guard let host = writer.currentCanonicalHost, writer.hasDetachedCanonicalHost,
              host.workspaceActivation?.retainedCarrierSessionID == sessionID,
              host.retainedControlRegistration == nil, writer.session.mcpControlContext == nil,
              !writer.session.runState.isActive, writer.scope.settlement(for: writer.session).canJoinHostDrain,
              let owners = preparedSessionRuntimes, owners.claimPreparedRuntimeVisit(sessionID)
        else { return false }
        defer { owners.finishPreparedRuntimeVisit(sessionID) }
        let released = await owners.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: false)
        return released || writer.scope.sessions[tabID] !== writer.session
    }
}

// MARK: - Runtime Host Presentation & Restoration Commands

extension AgentSessionRuntimeHost {
    func w25ScopeID() async -> UUID {
        scope.id
    }

    func w25WorkspaceActivationInfo() async -> (hasActivation: Bool, workspaceID: UUID?) {
        (workspaceActivation != nil, workspaceActivation?.key.owner.workspaceID)
    }

    func w25SetWorkspaceAdoptionPending(_ pending: Bool) async {
        guard workspaceActivation == nil else { return }
        scope.setWorkspaceAdoptionPending(pending)
    }

    func w25ObserveIndexCommits() async -> AsyncStream<(AgentSessionRuntimeStore.WriterIdentity, AgentSessionIndexEntry)> {
        scope.store.observeIndexCommitsStream()
    }

    func w25CanAcceptPeerIndexEntry(sessionID: UUID, identity: AgentSessionRuntimeStore.WriterIdentity) async -> Bool {
        guard identity.scopeID != scope.id,
              !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID)
        else { return false }
        switch scope.resolveWriter(sessionID: sessionID) {
        case .unavailable(.absent): return true
        case let .unique(writer) where writer.identity == identity: return true
        default: return false
        }
    }

    func w25CheckPostHandoffWriterStatus(
        sessionID: UUID, expectedWorkspaceID: UUID,
        previousIdentity: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID
    ) async -> (shouldReenterSelection: Bool, needsCanPresentCheck: Bool) {
        switch scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) {
        case .unavailable(.absent): return (true, false)
        case let .unique(successor):
            guard successor.identity != previousIdentity, successor.binding.tabID == tabID else { return (false, false) }
            return (true, successor.scope !== scope)
        case .conflicting, .unavailable: return (false, false)
        }
    }

    func w25WaitForUnavailableSessionRecovery(
        sessionID: UUID,
        preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)?
    ) async -> Bool {
        let resolution = scope.resolveWriter(sessionID: sessionID)
        let registry = AgentSessionDeletionRegistry.shared
        let blocked = registry.blocksNewOversight(sessionID: sessionID)
        if case .unavailable(.absent) = resolution, !blocked { return true }
        if blocked {
            guard registry.isDeletionInProgress(sessionID: sessionID) else { return false }
            return await registry.waitForDeletionAttemptToSettle(sessionID: sessionID) == nil
        }
        guard case let .unique(writer) = resolution else { return false }
        if writer.scope !== scope, !writer.session.runState.isActive,
           let host = writer.currentCanonicalHost,
           host.workspaceActivation?.retainedCarrierSessionID == sessionID,
           host.retainedControlRegistration == nil, writer.session.mcpControlContext == nil,
           writer.scope.settlement(for: writer.session).canJoinHostDrain,
           let owners = preparedSessionRuntimes, owners.hasPreparedRuntime(sessionID),
           owners.claimPreparedRuntimeVisit(sessionID)
        {
            defer { owners.finishPreparedRuntimeVisit(sessionID) }
            if await owners.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: false),
               case .unavailable(.absent) = scope.resolveWriter(sessionID: sessionID)
            {
                return true
            }
        }
        let targetScope = writer.scope
        for await changedIDs in scope.store.observeWriterRunStateChanges() {
            guard !Task.isCancelled else { return false }
            guard changedIDs.contains(sessionID), targetScope.isRetiring else { continue }
            if !registry.blocksNewOversight(sessionID: sessionID),
               case .unavailable(.absent) = scope.resolveWriter(sessionID: sessionID)
            {
                return true
            }
        }
        return false
    }

    func w25CheckDraftRestoreEligibility(
        tabID: UUID, expectedSessionID: UUID?, expectedWorkspaceID: UUID, draftText: String
    ) async -> (eligible: Bool, sessionID: UUID?, needsRestore: Bool) {
        guard let session = scope.sessions[tabID], let id = session.activeAgentSessionID,
              expectedSessionID == nil || expectedSessionID == id,
              session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative,
              case let .unique(writer) = scope.resolveWriter(sessionID: id, expectedWorkspaceID: expectedWorkspaceID),
              writer.scope === scope, writer.session === session, writer.isCurrent
        else { return (false, nil, false) }
        return (true, id, scope.drafts.text(for: tabID) != draftText)
    }

    func w25ConfirmRestoredDraftHasPrefix(
        tabID: UUID, expectedSessionID: UUID, expectedWorkspaceID: UUID, prefix: String
    ) async -> Bool {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == expectedSessionID,
              case let .unique(writer) = scope.resolveWriter(sessionID: expectedSessionID, expectedWorkspaceID: expectedWorkspaceID),
              writer.scope === scope, writer.session === session, writer.isCurrent
        else { return false }
        return scope.drafts.text(for: tabID).hasPrefix(prefix)
    }

    // MARK: Context Usage

    @discardableResult
    func w25IngestNonCodexTurnFinalization(
        promptTokens: Int?, completionTokens: Int?, contextUsedTokens: Int?, modelContextWindow: Int?, tabID: UUID
    ) async -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        return await w25IngestNonCodexTurnFinalization(
            promptTokens: promptTokens, completionTokens: completionTokens,
            contextUsedTokens: contextUsedTokens, modelContextWindow: modelContextWindow, session: session
        )
    }

    @discardableResult
    func w25IngestNonCodexTurnFinalization(
        promptTokens: Int?, completionTokens: Int?, contextUsedTokens: Int?, modelContextWindow: Int?, session: AgentTabSession
    ) async -> Bool {
        guard scope.usage.ingestNonCodexTurnFinalization(
            promptTokens: promptTokens, completionTokens: completionTokens,
            contextUsedTokens: contextUsedTokens, modelContextWindow: modelContextWindow, session: session
        ) else { return false }
        scope.persistence.scheduleSave(for: session)
        return true
    }

    @discardableResult
    func w25StartNonCodexTurnAccountingIfNeeded(forTabID tabID: UUID, initialMessage: String) async -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        return await w25StartNonCodexTurnAccountingIfNeeded(for: session, initialMessage: initialMessage)
    }

    @discardableResult
    func w25StartNonCodexTurnAccountingIfNeeded(for session: AgentTabSession, initialMessage: String) async -> Bool {
        guard scope.usage.startNonCodexTurnAccountingIfNeeded(for: session, initialMessage: initialMessage) else { return false }
        scope.persistence.scheduleSave(for: session)
        return true
    }

    // MARK: Runtime Metrics & Status Pills

    func w25ClaudeWakePressurePresentation(tabID: UUID) async -> ClaudeWakeContextPressure.Presentation? {
        scope.sessions[tabID].flatMap { .init(session: $0) }
    }

    func w25StatusPillsSessionSnapshot(tabID: UUID) async -> AgentStatusPillsSessionSnapshot? {
        scope.sessions[tabID]?.w25StatusPillsSessionSnapshot()
    }

    func w25SetCodexContextWindow(
        _ selection: CodexContextWindowPreferences.Selection?,
        for target: AgentCodexWindowProps,
        activeTabID: UUID?
    ) async -> (applied: Bool, snapshot: AgentStatusPillsSessionSnapshot?) {
        guard let activeTabID, let session = scope.sessions[activeTabID], !scope.isRetiring else { return (false, nil) }
        let currentSnapshot = session.w25StatusPillsSessionSnapshot()
        guard AgentCodexWindowProps(snapshot: currentSnapshot) == target else { return (false, currentSnapshot) }
        guard !target.isBusy, !session.terminalCommitInProgress, !session.isComposerSubmissionInFlight,
              !codexCoordinator.hasCodexStartupClaim(for: session),
              session.codexContextWindowSelectionRaw != selection?.rawValue
        else { return (false, currentSnapshot) }
        session.codexContextWindowSelection = selection
        codexCoordinator.retireIdleControllerForWindowChange(session)
        session.isDirty = true
        scope.persistence.scheduleSave(for: session)
        return (true, session.w25StatusPillsSessionSnapshot())
    }

    func w25SelectInitialStartLocation(
        _ selection: AgentModeViewModel.InitialStartLocation, tabID: UUID
    ) async -> (changed: Bool, snapshot: AgentStatusPillsSessionSnapshot?) {
        guard let session = scope.sessions[tabID] else { return (false, nil) }
        guard !session.isPreparingInitialWorktree, session.pendingInitialStartLocation != selection else {
            return (false, session.w25StatusPillsSessionSnapshot())
        }
        session.pendingInitialStartLocation = selection
        return (true, session.w25StatusPillsSessionSnapshot())
    }

    // MARK: Transcript Presentation & Snapshots

    private nonisolated static func w25TranscriptPresentationMetadata(
        from visibleRows: [AgentChatItem], workingBlocks: [AgentTranscriptRenderBlock],
        transcript: AgentTranscript, runState: AgentSessionRunState
    ) -> AgentTranscriptPresentationMetadata {
        let (activeContextBuilderCallID, activeContextBuilderResultID) = activeContextBuilderItems(in: visibleRows)
        let mostRecentEditID = visibleRows.last(where: { item in
            guard item.kind == .toolResult, let toolName = normalizedToolCardName(item.toolName) else { return false }
            return toolName == "apply_edits" || toolName == "apply_patch"
        })?.id
        var recentAssistantItemIDs = Set(visibleRows.filter { $0.kind == .assistant || $0.kind == .assistantInline }.suffix(2).map(\.id))
        if runState.isActive, let previousTurn = transcript.turns.dropLast().last {
            let previousTurnConclusionAssistantID = previousTurn.conclusionActivityID
                ?? previousTurn.allActivities.reversed().first(where: { $0.itemKind == .assistant || $0.itemKind == .assistantInline })?.id
            if let previousTurnConclusionAssistantID { recentAssistantItemIDs.insert(previousTurnConclusionAssistantID) }
        }
        let latestUserMessageID = visibleRows.last(where: { $0.kind == .user })?.id
        let dynamicSummaryLockTargetTurnID: UUID? = {
            guard runState.isActive, let latestTurn = transcript.turns.last else { return nil }
            let hasToolActivity = latestTurn.allActivities.contains { $0.itemKind == .toolCall || $0.itemKind == .toolResult }
            let hasDynamicSummaryBlock = workingBlocks.contains { $0.turnID == latestTurn.id && ($0.kind == .activityCluster || $0.kind == .groupedHistory) }
            return (hasToolActivity || hasDynamicSummaryBlock) ? latestTurn.id : nil
        }()
        return .init(
            latestUserMessageID: latestUserMessageID, latestTurnID: transcript.turns.last?.id,
            dynamicSummaryLockTargetTurnID: dynamicSummaryLockTargetTurnID,
            recentAssistantItemIDs: recentAssistantItemIDs,
            activeContextBuilderCallItemID: activeContextBuilderCallID,
            activeContextBuilderResultItemID: activeContextBuilderResultID,
            mostRecentEditItemID: mostRecentEditID
        )
    }

    func w25TranscriptPresentationSnapshot(from session: AgentTabSession, revision: Int) -> AgentTranscriptPresentationSnapshot {
        let unbuiltTurns = AgentSessionTranscriptRuntime.unbuiltRequestTurns(for: session)
        let visibleProjection = AgentTranscriptProjectionBuilder.appendingRequests(of: unbuiltTurns, to: session.transcriptProjection)
        let workingProjection = AgentTranscriptProjectionBuilder.appendingRequests(of: unbuiltTurns, to: session.workingTranscriptProjection)
        var transcript = session.transcript
        if !unbuiltTurns.isEmpty { transcript.turns += unbuiltTurns }
        let archivedHistoryState = session.archivedTranscriptSnapshot.historyState
        let nextVisibleBlocks = visibleProjection.archivedBlocks.isEmpty ? visibleProjection.workingBlocks : visibleProjection.archivedBlocks + visibleProjection.workingBlocks
        let nextVisibleRows = visibleProjection.archivedRows.isEmpty ? visibleProjection.workingRows : visibleProjection.archivedRows + visibleProjection.workingRows
        return .init(
            tabID: session.tabID, revision: revision,
            visibleBlocks: nextVisibleBlocks, workingBlocks: workingProjection.workingBlocks,
            visibleRows: nextVisibleRows, workingRows: workingProjection.workingRows,
            rowAnchorIndex: visibleProjection.rowAnchorIndex, anchorBlockIndex: visibleProjection.anchorBlockIndex,
            archivedHistoryState: archivedHistoryState,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: session.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: archivedHistoryState.hasArchivedHistory && !session.isCompressedHistoryRevealed,
            bindingsHydrated: session.authoritativeHydratedBindingTransitionGeneration != nil,
            hydratedPersistentBinding: session.authoritativeHydratedBinding,
            hydratedBindingTransitionGeneration: session.authoritativeHydratedBindingTransitionGeneration,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            metadata: Self.w25TranscriptPresentationMetadata(from: nextVisibleRows, workingBlocks: workingProjection.workingBlocks, transcript: transcript, runState: session.runState),
            rawToolResultPayloadRenderRevisionByItemID: session.rawToolResultPayloadRenderRevisionByItemID
        )
    }

    func w25BuildBindingsSnapshot(
        for session: AgentTabSession, revision: Int,
        restorationStore: AgentTranscriptRestorationStore?, includeDebugSummary: Bool = false
    ) -> AgentW25SessionBindingsSnapshot {
        let presentation = w25TranscriptPresentationSnapshot(from: session, revision: revision)
        let debugSummary: AgentW25DebugBindingsSummary? = if includeDebugSummary {
            AgentW25DebugBindingsSummary(
                itemsCount: session.items.count,
                workingRowsCount: session.workingTranscriptProjection.workingRows.count,
                visibleRowsCount: session.transcriptProjection.archivedRows.count + session.transcriptProjection.workingRows.count,
                archivedHidden: session.archivedTranscriptSnapshot.historyState.hasArchivedHistory && !session.isCompressedHistoryRevealed,
                hasPendingApproval: session.pendingApproval != nil,
                liveBashCount: session.bashLiveExecutionByKey.count,
                runtimeFootersCount: session.agentMessageRuntimeFootersByItemID.count,
                sourceTailDebug: AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(session.items),
                workingRowTailDebug: AgentSessionTranscriptRefreshRuntime.transcriptRowDebugWindow(session.workingTranscriptProjection.workingRows),
                workingBlockTailDebug: AgentSessionTranscriptRefreshRuntime.transcriptBlockDebugWindow(session.workingTranscriptProjection.workingBlocks)
            )
        } else {
            nil
        }
        let claudeEffort: ClaudeCodeEffortLevel? = session.selectedAgent.usesClaudeTooling
            ? claudeCoordinator.displayedClaudeEffortLevel(for: session) : nil
        return AgentW25SessionBindingsSnapshot(
            tabID: session.tabID, sessionIdentity: ObjectIdentifier(session),
            isInstalledInScope: scope.sessions[session.tabID] === session,
            canSynchronizeDerivedTranscript: scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: true),
            canSynchronizeDerivedTranscriptUnloaded: scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: false),
            persistentSessionBindingIdentity: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            authoritativeHydratedBinding: session.authoritativeHydratedBinding,
            authoritativeHydratedBindingTransitionGeneration: session.authoritativeHydratedBindingTransitionGeneration,
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            sourceItemsRevision: session.sourceItemsRevision,
            assistantDeltaFlushGeneration: session.assistantDeltaFlushGeneration,
            transcriptPresentation: presentation,
            transcriptCanonicalVisibleRowCount: session.transcriptCanonicalVisibleRowCount,
            followArmingState: session.transcriptAutoFollowArmingState,
            bashLiveExecutionByTranscriptItemID: session.bashLiveExecutionByTranscriptItemID,
            runtimeFootersByItemID: session.agentMessageRuntimeFootersByItemID,
            runState: session.runState, uiWaitingPrompt: session.uiWaitingPrompt,
            runningStatusText: session.runningStatusText, activeAgentRunStartedAt: session.activeAgentRunStartedAt,
            uiPendingAskUser: session.uiPendingAskUser, uiPendingUserInputRequest: session.uiPendingUserInputRequest,
            uiPendingApproval: session.uiPendingApproval, uiPendingPermissionsRequest: session.uiPendingPermissionsRequest,
            uiPendingMCPElicitationRequest: session.uiPendingMCPElicitationRequest,
            uiPendingApplyEditsReview: session.uiPendingApplyEditsReview,
            uiPendingWorktreeMergeReview: session.uiPendingWorktreeMergeReview,
            runID: session.runID,
            latestUserSequenceIndex: session.items.last(where: { $0.kind == .user })?.sequenceIndex,
            autoEditEnabled: session.autoEditEnabled, permissionProfile: session.permissionProfile,
            isMCPControlled: session.mcpControlContext != nil,
            usesSubagentPolicy: session.w25UsesSubagentPermissionPolicy(),
            claudeEffortLevel: claudeEffort, codexContextUsage: session.codexContextUsage,
            contextUsageSnapshot: session.contextUsageSnapshot,
            pendingFileAttachments: session.pendingFileAttachments,
            pendingTaggedFileAttachments: session.pendingTaggedFileAttachments,
            selectedAgent: session.selectedAgent, selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            selectedWorkflow: session.selectedWorkflow,
            transcriptAnalyticsSnapshot: session.transcriptAnalyticsSnapshot,
            claudeWakePressure: .init(session: session),
            statusPillsSnapshot: session.w25StatusPillsSessionSnapshot(),
            transcriptFacts: session.w25TranscriptSessionFacts(),
            draftReplacementSequence: scope.drafts.ledger.tabs[session.tabID]?.replacementSequence ?? 0,
            restorationRecord: restorationStore?.record(for: session.tabID),
            debugSummary: debugSummary
        )
    }

    private func w25CanBuildActiveTranscriptBindings(
        for session: AgentTabSession, currentTabID: UUID?, allowHeadlessFallback: Bool,
        currentPresentationTabID: UUID?, hasWorkspaceManager: Bool, activeSessionIDForTab: UUID?
    ) -> Bool {
        guard scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: true) else { return false }
        if let binding = session.persistentSessionBindingIdentity, hasWorkspaceManager, activeSessionIDForTab != binding.sessionID { return false }
        if currentTabID == session.tabID { return true }
        guard allowHeadlessFallback else { return false }
        return currentPresentationTabID == nil || currentPresentationTabID == session.tabID
    }

    func w25PrepareApplySessionToBindings(
        session: AgentTabSession, currentTabID: UUID?, allowHeadlessFallback: Bool,
        currentPresentationTabID: UUID?, hasWorkspaceManager: Bool, activeSessionIDForTab: UUID?,
        revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25SessionBindingsSnapshot {
        if w25CanBuildActiveTranscriptBindings(
            for: session, currentTabID: currentTabID, allowHeadlessFallback: allowHeadlessFallback,
            currentPresentationTabID: currentPresentationTabID, hasWorkspaceManager: hasWorkspaceManager, activeSessionIDForTab: activeSessionIDForTab
        ) {
            session.markCurrentBindingHydrated()
            if session.selectedAgent != .codexExec, !session.pendingAssistantDelta.isEmpty {
                scope.stream.flushPendingAssistantDelta(session)
            }
            _ = scope.observation.catchUpDerivedTranscriptIfNeeded(
                for: session, reason: .liveMutation, validateProjectionIntegrity: true,
                publishPresentation: true, keepsAppliedWhileRebuilding: false
            )
        }
        return w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore)
    }

    func w25PrepareUpdateBindingsSnapshot(
        session: AgentTabSession, rebuildsTranscript: Bool, currentTabID: UUID?, allowHeadlessFallback: Bool,
        currentPresentationTabID: UUID?, hasWorkspaceManager: Bool, activeSessionIDForTab: UUID?,
        revision: Int, restorationStore: AgentTranscriptRestorationStore?, includeDebugSummary: Bool
    ) async -> AgentW25SessionBindingsSnapshot {
        if rebuildsTranscript, w25CanBuildActiveTranscriptBindings(
            for: session, currentTabID: currentTabID, allowHeadlessFallback: allowHeadlessFallback,
            currentPresentationTabID: currentPresentationTabID, hasWorkspaceManager: hasWorkspaceManager, activeSessionIDForTab: activeSessionIDForTab
        ) {
            _ = scope.observation.catchUpDerivedTranscriptIfNeeded(
                for: session, reason: .liveMutation, validateProjectionIntegrity: false,
                publishPresentation: true, keepsAppliedWhileRebuilding: true
            )
        }
        w25_refreshSnapshotCache(for: session)
        return w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore, includeDebugSummary: includeDebugSummary)
    }

    func w25FetchVisibleTabPresentationSnapshot(
        tabID: UUID, expectedGeneration: Int, currentPresentation: AgentTranscriptPresentationSnapshot,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?, activeSessionIDForTab: UUID?,
        isCurrentTab: Bool, allowHeadlessFallback: Bool, restorationStore: AgentTranscriptRestorationStore?
    ) async -> (visible: AgentModeViewModel.AgentVisibleTabPresentationSnapshot, bindings: AgentW25SessionBindingsSnapshot)? {
        guard let session = scope.sessions[tabID],
              scope.observation.canSynchronizeDerivedTranscript(for: session, requiringLoadedPersistedState: true)
        else { return nil }
        if let binding = session.persistentSessionBindingIdentity, let activeSessionIDForTab, activeSessionIDForTab != binding.sessionID { return nil }
        if !isCurrentTab {
            guard allowHeadlessFallback, currentPresentation.tabID == nil || currentPresentation.tabID == tabID else { return nil }
        }
        _ = scope.observation.catchUpDerivedTranscriptIfNeeded(
            for: session, reason: .liveMutation, validateProjectionIntegrity: false, publishPresentation: true, keepsAppliedWhileRebuilding: true
        )
        let baseRevision = currentPresentation.revision
        let candidate = w25TranscriptPresentationSnapshot(from: session, revision: baseRevision)
        let nextRevision = candidate.contentEqualsExcludingPerformance(currentPresentation) ? baseRevision : baseRevision &+ 1
        let presentation = AgentTranscriptPresentationSnapshot(
            tabID: candidate.tabID, revision: nextRevision,
            visibleBlocks: candidate.visibleBlocks, workingBlocks: candidate.workingBlocks,
            visibleRows: candidate.visibleRows, workingRows: candidate.workingRows,
            rowAnchorIndex: candidate.rowAnchorIndex, anchorBlockIndex: candidate.anchorBlockIndex,
            archivedHistoryState: candidate.archivedHistoryState,
            isCompressedHistoryRevealed: candidate.isCompressedHistoryRevealed,
            isTranscriptWindowExpanded: candidate.isTranscriptWindowExpanded,
            isWindowCappedWhileActive: candidate.isWindowCappedWhileActive,
            bindingsHydrated: candidate.bindingsHydrated,
            hydratedPersistentBinding: candidate.hydratedPersistentBinding,
            hydratedBindingTransitionGeneration: candidate.hydratedBindingTransitionGeneration,
            performanceSnapshot: session.transcriptPerformanceSnapshot,
            metadata: candidate.metadata,
            rawToolResultPayloadRenderRevisionByItemID: candidate.rawToolResultPayloadRenderRevisionByItemID
        )
        let presentationScope = owner.map {
            AgentSessionPresentationScope(
                owner: $0, tabID: session.tabID, sessionIdentity: ObjectIdentifier(session),
                binding: session.persistentSessionBindingIdentity, bindingTransitionGeneration: session.bindingTransitionGeneration
            )
        }
        let visible = AgentModeViewModel.AgentVisibleTabPresentationSnapshot(
            tabID: session.tabID, sessionActivationGeneration: expectedGeneration,
            presentationScope: presentationScope, presentation: presentation,
            followBindingState: .init(tabID: session.tabID, armingState: session.transcriptAutoFollowArmingState),
            activeBashLiveExecutionByItemID: session.bashLiveExecutionByTranscriptItemID,
            runtimeFooterByItemID: session.agentMessageRuntimeFootersByItemID,
            archivedBlocks: session.archivedTranscriptSnapshot.blocks,
            displayMaskRevision: session.quietLedger.displayMaskRevision,
            restorationRecoveryNotice: session.restorationRecoveryNotice,
            runState: session.runState, runningStatusText: session.runningStatusText,
            activeAgentRunStartedAt: session.activeAgentRunStartedAt
        )
        return (visible, w25BuildBindingsSnapshot(for: session, revision: nextRevision, restorationStore: restorationStore))
    }

    func w25IncrementProjectionPublishCount(tabID: UUID) async {
        #if DEBUG || EDIT_FLOW_PERF
            scope.sessions[tabID]?.transcriptPerformanceSnapshot.projectionPublishCount += 1
        #else
            _ = tabID
        #endif
    }

    func w25ClearCurrentBindingHydration(tabID: UUID) async {
        scope.sessions[tabID]?.clearCurrentBindingHydration()
    }

    func w25MarkCurrentBindingHydrated(tabID: UUID) async -> AgentW25HydratedBindingResult? {
        guard let session = scope.sessions[tabID], session.hasLoadedPersistedState, !session.bindingTransitionInProgress else { return nil }
        session.markCurrentBindingHydrated()
        return AgentW25HydratedBindingResult(
            tabID: tabID,
            hydratedPersistentBinding: session.authoritativeHydratedBinding,
            hydratedBindingTransitionGeneration: session.authoritativeHydratedBindingTransitionGeneration
        )
    }

    func w25SetCompressedHistoryVisibility(
        tabID: UUID, isRevealed: Bool, revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25SessionBindingsSnapshot? {
        guard let session = scope.sessions[tabID], session.isCompressedHistoryRevealed != isRevealed else { return nil }
        session.isCompressedHistoryRevealed = isRevealed
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        return w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore)
    }

    func w25SetTranscriptWindowExpanded(
        tabID: UUID, isExpanded: Bool, revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25SessionBindingsSnapshot? {
        guard let session = scope.sessions[tabID], session.isTranscriptWindowExpanded != isExpanded else { return nil }
        session.isTranscriptWindowExpanded = isExpanded
        session.transcriptProjection = AgentSessionTranscriptRuntime.materializedProjection(for: session)
        return w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore)
    }

    func w25PerformScopedUIRefresh(
        tabID: UUID, scopes: Set<AgentSessionPresentationRefreshScope>,
        currentTabID: UUID?, allowHeadlessFallback: Bool, currentPresentationTabID: UUID?,
        hasWorkspaceManager: Bool, activeSessionIDForTab: UUID?,
        revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25ScopedRefreshResult? {
        guard let session = scope.sessions[tabID] else { return nil }
        let includesTranscriptRuntime = scopes.contains(.transcriptRuntime)
        let includesRuntimeMetrics = scopes.contains(.runtimeMetrics)
        if includesTranscriptRuntime, !session.terminalCommitInProgress, w25CanBuildActiveTranscriptBindings(
            for: session, currentTabID: currentTabID, allowHeadlessFallback: allowHeadlessFallback,
            currentPresentationTabID: currentPresentationTabID, hasWorkspaceManager: hasWorkspaceManager, activeSessionIDForTab: activeSessionIDForTab
        ) {
            _ = scope.observation.catchUpDerivedTranscriptIfNeeded(
                for: session, reason: .liveMutation, validateProjectionIntegrity: false, publishPresentation: true, keepsAppliedWhileRebuilding: true
            )
        }
        return AgentW25ScopedRefreshResult(
            tabID: tabID,
            bashLiveExecutionByItemID: includesTranscriptRuntime ? session.bashLiveExecutionByTranscriptItemID : nil,
            codexContextUsage: includesRuntimeMetrics ? session.codexContextUsage : nil,
            contextUsageSnapshot: includesRuntimeMetrics ? session.contextUsageSnapshot : nil,
            includesRuntimeMetrics: includesRuntimeMetrics, includesTranscriptRuntime: includesTranscriptRuntime,
            bindingsSnapshot: w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore)
        )
    }

    func w25MakeAssistantPresentationRequestSync(
        session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64
    ) -> (request: AgentModeViewModel.AssistantPresentationRequest, canAdmitRuntime: Bool) {
        let request = AgentModeViewModel.AssistantPresentationRequest(
            tabID: session.tabID, sessionIdentity: ObjectIdentifier(session),
            persistentBinding: session.persistentSessionBindingIdentity,
            bindingTransitionGeneration: session.bindingTransitionGeneration,
            sourceItemsRevision: sourceItemsRevision, flushGeneration: flushGeneration
        )
        let canAdmitRuntime = scope.sessions[session.tabID] === session
            && !session.bindingTransitionInProgress && session.hasLoadedPersistedState
            && session.sourceItemsRevision == sourceItemsRevision && session.assistantDeltaFlushGeneration == flushGeneration
        return (request, canAdmitRuntime)
    }

    func w25MakeAssistantPresentationRequest(
        session: AgentTabSession, sourceItemsRevision: Int, flushGeneration: UInt64
    ) async -> (request: AgentModeViewModel.AssistantPresentationRequest, canAdmitRuntime: Bool) {
        w25MakeAssistantPresentationRequestSync(
            session: session, sourceItemsRevision: sourceItemsRevision, flushGeneration: flushGeneration
        )
    }

    func w25PerformAssistantPresentationRefresh(
        tabID: UUID, request: AgentModeViewModel.AssistantPresentationRequest,
        currentTabID: UUID?, allowHeadlessFallback: Bool, currentPresentationTabID: UUID?,
        hasWorkspaceManager: Bool, activeSessionIDForTab: UUID?,
        revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> (admitted: Bool, didRefreshDerived: Bool, snapshot: AgentW25SessionBindingsSnapshot?) {
        func runtimeAdmits(_ session: AgentTabSession) -> Bool {
            scope.sessions[tabID] === session && ObjectIdentifier(session) == request.sessionIdentity
                && !session.bindingTransitionInProgress && session.hasLoadedPersistedState
                && session.persistentSessionBindingIdentity == request.persistentBinding
                && session.bindingTransitionGeneration == request.bindingTransitionGeneration
                && session.sourceItemsRevision == request.sourceItemsRevision
                && session.assistantDeltaFlushGeneration == request.flushGeneration
        }
        guard let session = scope.sessions[tabID], runtimeAdmits(session) else { return (false, false, nil) }
        let canBuild = w25CanBuildActiveTranscriptBindings(
            for: session, currentTabID: currentTabID, allowHeadlessFallback: allowHeadlessFallback,
            currentPresentationTabID: currentPresentationTabID, hasWorkspaceManager: hasWorkspaceManager, activeSessionIDForTab: activeSessionIDForTab
        )
        let didRefreshDerived = canBuild
            ? scope.observation.catchUpDerivedTranscriptIfNeeded(
                for: session, reason: .liveMutation, validateProjectionIntegrity: false, publishPresentation: true, keepsAppliedWhileRebuilding: true
            )
            : false
        guard runtimeAdmits(session) else { return (false, didRefreshDerived, nil) }
        return (true, didRefreshDerived, w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore))
    }

    func w25SelectWorkflow(
        _ workflow: AgentWorkflowDefinition?, tabID: UUID, isCurrentTab: Bool
    ) async -> (applied: Bool, session: AgentTabSession?, statusPills: AgentStatusPillsSessionSnapshot?) {
        guard let session = scope.sessions[tabID] else { return (false, nil, nil) }
        if !isCurrentTab {
            guard let id = session.activeAgentSessionID,
                  case let .unique(writer) = scope.resolveWriter(sessionID: id),
                  writer.scope === scope,
                  let command = try? writer.admitCommand().get(),
                  command.writer.session === session
            else { return (false, nil, nil) }
        }
        let priorRecovery = session.composerState.recoveredQueue
        session.userWorkflowSelectionMutationGeneration &+= 1
        session.selectedWorkflow = workflow
        if session.composerState.recoveredQueue != priorRecovery {
            session.isDirty = true
            scope.persistence.scheduleSave(for: session)
        }
        w25_refreshSnapshotCache(for: session)
        return (true, session, session.w25StatusPillsSessionSnapshot())
    }

    func w25SetTranscriptAutoFollowArmingState(_ state: AgentModeViewModel.AgentTranscriptAutoFollowArmingState, tabID: UUID) async -> Bool {
        guard let session = scope.sessions[tabID], session.transcriptAutoFollowArmingState != state else { return false }
        session.transcriptAutoFollowArmingState = state
        return true
    }

    func w25RefreshDerivedTranscriptState(
        session: AgentTabSession, reason: AgentModeViewModel.DerivedTranscriptRefreshReason,
        revision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25SessionBindingsSnapshot {
        AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: reason)
        return w25BuildBindingsSnapshot(for: session, revision: revision, restorationStore: restorationStore)
    }

    func w25DeferQuietDisplayForTerminalCommitIfNeeded(tabID: UUID) async -> Bool {
        scope.sessions[tabID]?.deferQuietDisplayForTerminalCommitIfNeeded() ?? false
    }

    func w25TabIDAndRunState(for session: AgentTabSession) async -> (tabID: UUID, runState: AgentSessionRunState) {
        (session.tabID, session.runState)
    }

    #if DEBUG
        func w25ApplyQuietW0ScalePresentation(_ presentation: AgentBuiltTranscriptPresentation, to session: AgentTabSession) async {
            AgentSessionTranscriptRefreshRuntime.applyBuiltTranscriptPresentation(presentation, sourceItems: session.items, isLiveRefresh: true, to: session)
        }

        func w25RecordAgentPerfSessionSnapshot(for session: AgentTabSession, source: String, perfRecorder: any AgentModePerfRecording) {
            guard perfRecorder.isEnabled else { return }
            let projectionCacheRowCount = session.turnProjectionCaches.values.reduce(0) { $0 + $1.workingRows.count + $1.archivedRows.count }
            let projectionCacheBlockCount = session.turnProjectionCaches.values.reduce(0) { $0 + $1.workingBlocks.count + $1.archivedBlocks.count }
            let ephemeralPayloadBytes = session.ephemeralToolResultPayloadByItemID.values.reduce(0) { $0 + $1.utf8.count }
            let bashLiveOutputBytes = session.bashLiveExecutionByKey.values.reduce(0) { $0 + ($1.output?.utf8.count ?? 0) }
            let pendingCommandOutputBytes = session.pendingCommandRunningByKey.values.reduce(0) { $0 + ($1.appendedOutput?.utf8.count ?? 0) }
            let reasoningBytes = session.codexReasoningSegmentsByKey.values.reduce(0) { $0 + $1.summaryMarkdown.utf8.count + $1.bodyMarkdown.utf8.count }
                + session.claudeReasoningStatusBuffer.utf8.count + (session.claudeReasoningStatusPendingText?.utf8.count ?? 0) + session.pendingAssistantDelta.utf8.count
            let pendingInstructionBytes = session.pendingInstructions.reduce(0) { $0 + $1.providerText.utf8.count }
            let ownership = session.activeRunOwnership
            let liveness = session.activeRunLiveness
            let nowNS = DispatchTime.now().uptimeNanoseconds
            let ageMS: (UInt64?) -> AgentPerfSnapshotValue = { ts in
                guard let ts, ts <= nowNS else { return .null }
                return .double(Double(nowNS - ts) / 1_000_000)
            }
            let fields: [String: AgentPerfSnapshotValue] = [
                "source": .init(source), "agent": .init(session.selectedAgent.rawValue),
                "runState": .init(String(describing: session.runState)),
                "runAttemptID": .init(perfRecorder.shortID(ownership?.attemptID)),
                "runBindingTabID": .init(perfRecorder.shortID(ownership?.binding.tabID)),
                "runBindingPersistentSessionID": .init(perfRecorder.shortID(ownership?.binding.persistentSessionID)),
                "runBindingGeneration": .init(perfRecorder.shortID(ownership?.binding.generation)),
                "runLifecycleStage": .init(liveness?.stage.rawValue ?? "nil"),
                "runRetryIntent": .init(liveness?.retryIntent.rawValue ?? "nil"),
                "runProgressSequence": .init(liveness?.lastAcceptedSequence ?? 0),
                "runLastSignalAgeMS": ageMS(liveness?.lastSignalUptimeNanoseconds),
                "runLastRealProgressAgeMS": ageMS(liveness?.lastRealProgressUptimeNanoseconds),
                "runLastHeartbeatAgeMS": ageMS(liveness?.lastHeartbeatUptimeNanoseconds),
                "items": .init(session.items.count), "turns": .init(session.transcript.turns.count),
                "baseWorkingRows": .init(session.baseTranscriptProjection.workingRows.count),
                "baseArchivedRows": .init(session.baseTranscriptProjection.archivedRows.count),
                "fullWorkingRows": .init(session.fullTranscriptProjection.workingRows.count),
                "fullArchivedRows": .init(session.fullTranscriptProjection.archivedRows.count),
                "workingRows": .init(session.workingTranscriptProjection.workingRows.count),
                "visibleRows": .init(session.transcriptProjection.workingRows.count + session.transcriptProjection.archivedRows.count),
                "turnProjectionCaches": .init(session.turnProjectionCaches.count),
                "projectionCacheRows": .init(projectionCacheRowCount),
                "projectionCacheBlocks": .init(projectionCacheBlockCount),
                "ephemeralPayloads": .init(session.ephemeralToolResultPayloadByItemID.count),
                "ephemeralPayloadBytes": .init(ephemeralPayloadBytes),
                "bashLiveExecutions": .init(session.bashLiveExecutionByKey.count),
                "bashLiveOutputBytes": .init(bashLiveOutputBytes),
                "pendingCommandRunning": .init(session.pendingCommandRunningByKey.count),
                "pendingCommandOutputBytes": .init(pendingCommandOutputBytes),
                "reasoningSegments": .init(session.codexReasoningSegmentsByKey.count),
                "reasoningBytes": .init(reasoningBytes),
                "runtimeFooters": .init(session.agentMessageRuntimeFootersByItemID.count),
                "pendingInstructions": .init(session.pendingInstructions.count),
                "pendingInstructionBytes": .init(pendingInstructionBytes),
                "providerTokenUsageTurns": .init(session.providerTokenUsageByTurn.count),
                "dirty": .init(session.isDirty)
            ]
            perfRecorder.recordSessionSnapshot(tabID: session.tabID, fields: fields)
        }

        func w25RecordPerfSessionSnapshots(source: String, tabIDs: Set<UUID>?, perfRecorder: any AgentModePerfRecording) async -> [UUID] {
            guard perfRecorder.isEnabled else { return [] }
            var recorded: [UUID] = []
            for session in scope.sessions.values where tabIDs?.contains(session.tabID) ?? true {
                w25RecordAgentPerfSessionSnapshot(for: session, source: source, perfRecorder: perfRecorder)
                recorded.append(session.tabID)
            }
            return recorded
        }
    #endif

    // MARK: Transcript Restoration & Hydration

    func w25MakeUnadmittedSession(tabID: UUID) async -> AgentTabSession {
        Self.w25MakeUnadmittedSessionSync(tabID: tabID)
    }

    // W4-REMOVE: Used only by `AgentModeViewModel.unadmittedSession(tabID:)` shim.
    static func w25MakeUnadmittedSessionSync(tabID: UUID) -> AgentTabSession {
        let session = AgentTabSession(tabID: tabID)
        session.workspaceAdoptionPending = { true }
        return session
    }

    func w25RestoreReadinessAfterRefusedTransition(
        _ readiness: AgentSessionRestorationReadiness, session: AgentTabSession,
        expectedTransition: AgentPersistentBindingTransitionToken
    ) async {
        guard scope.sessions[session.tabID] === session else { return }
        session.restoreReadinessAfterRefusedTransition(readiness, expectedTransition: expectedTransition)
        if scope.sessions[session.tabID] === session,
           session.oversight.periodicIdleWakeEnabled, session.permitsBoundOperationAndSave,
           let links = scope.linkExecution,
           let endpoint = links.agentSessionLinkObserverEndpoint(tabID: session.tabID)
        {
            links.agentSessionLinkReconcilePeriodicWake(for: endpoint)
        }
        w25_refreshSnapshotCache(for: session)
    }

    func w25AdmitSavedLoadAttempt(
        in store: AgentTranscriptRestorationStore, scope presentationScope: AgentSessionPresentationScope,
        commitToken: AgentPersistedHydrationCommitToken, sourceItemsRevision: Int, retriedAttemptID: UUID?
    ) async -> AgentPersistedLoadAttempt {
        store.admit(in: presentationScope, commitToken: commitToken, sourceItemsRevision: sourceItemsRevision, retriedAttemptID: retriedAttemptID)
    }

    func w25PrepareRetryTranscriptRestoration(
        tabID: UUID, target: AgentTranscriptRetryTarget, expectedScope: AgentSessionPresentationScope,
        restorationStore: AgentTranscriptRestorationStore, suppressesPersistence: Bool
    ) async -> (result: AgentTranscriptRetryResult, replacement: AgentPersistedLoadAttempt?, session: AgentTabSession?) {
        guard let session = scope.sessions[tabID],
              let record = restorationStore.record(for: tabID), record.scope == expectedScope
        else { return (.stale, nil, nil) }
        guard session.sourceItemsRevision == target.sourceItemsRevision, !suppressesPersistence,
              session.items.isEmpty, session.archivedTranscriptSnapshot.blocks.isEmpty,
              !session.runState.isActive, !session.hasBindingBlockingInteraction,
              let binding = session.persistentSessionBindingIdentity
        else { return (.notRetryable, nil, nil) }
        switch record.phase {
        case let .loading(attempt) where attempt.retriedAttemptID == target.attemptID:
            return (.alreadyLoading, nil, nil)
        case let .settled(attempt, exit) where attempt.attemptID == target.attemptID:
            guard exit == .missingPayload || exit == .loadFailed || exit == .cancelled else { return (.notRetryable, nil, nil) }
        default:
            return (.stale, nil, nil)
        }
        session.hasLoadedPersistedState = false
        session.resetInterruptedRestorationToPending()
        let commitToken = AgentPersistedHydrationCommitToken(transition: session.persistentBindingTransitionToken(), requestedSessionID: binding.sessionID)
        let replacement = restorationStore.admit(in: expectedScope, commitToken: commitToken, sourceItemsRevision: session.sourceItemsRevision, retriedAttemptID: target.attemptID)
        return (.started, replacement, session)
    }

    func w25SettleCancelledSavedLoadAttempt(
        session: AgentTabSession, attempt: AgentPersistedLoadAttempt?,
        restorationStore: AgentTranscriptRestorationStore, expectedScope: AgentSessionPresentationScope?
    ) async -> Bool {
        guard !scope.isRetiring, scope.sessions[session.tabID] === session, !session.bindingTransitionInProgress else { return false }
        let isCurrent = if let attempt {
            restorationStore.record(for: session.tabID)?.phase == .loading(attempt) && attempt.scope == expectedScope
        } else {
            restorationStore.record(for: session.tabID)?.attempt == nil
        }
        guard isCurrent else { return false }
        session.recordRestorationInterrupted()
        if let attempt { _ = restorationStore.settle(attempt, exit: .cancelled, missingOrigin: nil) }
        return true
    }

    func w25SettleUnstartedPersistedLoadFailure(
        session: AgentTabSession, commitToken: AgentPersistedHydrationCommitToken, startRevision: Int,
        expectedScope: AgentSessionPresentationScope?, suppressesPersistence: Bool, restorationStore: AgentTranscriptRestorationStore
    ) async -> (attempt: AgentPersistedLoadAttempt?, exit: AgentPersistedLoadExit?, shouldApplyBindings: Bool) {
        guard scope.sessions[session.tabID] === session, !session.bindingTransitionInProgress, !scope.isRetiring,
              session.persistentSessionBindingIdentity == commitToken.transition.binding,
              session.bindingTransitionGeneration == commitToken.transition.transitionGeneration
        else { return (nil, nil, false) }
        if suppressesPersistence {
            let attempt = expectedScope.map { restorationStore.admit(in: $0, commitToken: commitToken, sourceItemsRevision: startRevision, retriedAttemptID: nil) }
            session.hasLoadedPersistedState = true
            if let attempt { _ = restorationStore.settle(attempt, exit: .persistenceSuppressed, missingOrigin: nil) }
            return (attempt, .persistenceSuppressed, false)
        }
        guard !session.qualifiedRestorationReadiness.isCreating, !session.qualifiedRestorationReadiness.isAuthoritative else { return (nil, nil, false) }
        let attempt = expectedScope.map { restorationStore.admit(in: $0, commitToken: commitToken, sourceItemsRevision: startRevision, retriedAttemptID: nil) }
        let superseded = session.sourceItemsRevision != startRevision
        session.recordRestorationTerminal(superseded ? .sourceRevisionSuperseded : .loadFailed)
        session.hasLoadedPersistedState = true
        let exit: AgentPersistedLoadExit = superseded ? .sourceRevisionSuperseded : .loadFailed
        if let attempt { _ = restorationStore.settle(attempt, exit: exit, missingOrigin: nil) }
        return (attempt, exit, superseded)
    }

    func w25PerformPersistedSessionLoad(
        session: AgentTabSession, hydrationToken: AgentPersistedHydrationCommitToken?,
        hydration: AgentSessionHydrationRuntime.Attempt?, startRevision: Int,
        attempt: AgentPersistedLoadAttempt?, loadOperationID: UUID, suppressesPersistence: Bool,
        workspace: WorkspaceModel?, resolvedDisplayName: String, unavailableDocumentURL: URL?,
        isOpeningFromLink: Bool, availability: AgentModelCatalog.AvailabilityContext,
        codexDynamicModels: [CodexAppServerClient.RemoteModel],
        ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry],
        availableWorkflows: [AgentWorkflowDefinition], dataService: AgentSessionDataService,
        restorationStore: AgentTranscriptRestorationStore,
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?, baseRevision: Int
    ) async -> AgentW25PersistedLoadResult {
        // A retained host can be presented again under a new activation epoch. Qualify
        // this load against the presenter that issued it, including after the disk read.
        func presenterIsCurrent() -> Bool {
            guard let activation = workspaceActivation else { return true }
            guard let owner, let presenter = activation.lifecycleProjectionOwner else { return activation.isPresenterCurrent }
            let snapshot = presenter.w25_snapshot()
            return activation.isCurrent && owner.workspaceID == activation.key.owner.workspaceID
                && snapshot.isOwnerCurrent && snapshot.owner == owner
        }
        func currentScope() -> AgentSessionPresentationScope? {
            owner.map {
                AgentSessionPresentationScope(
                    owner: $0, tabID: session.tabID, sessionIdentity: ObjectIdentifier(session),
                    binding: session.persistentSessionBindingIdentity, bindingTransitionGeneration: session.bindingTransitionGeneration
                )
            }
        }
        func isOperationCurrent() -> Bool {
            guard session.activePersistedLoadID == loadOperationID, !session.bindingTransitionInProgress else { return false }
            guard presenterIsCurrent(), scope.sessions[session.tabID] === session else { return true }
            if let attempt { return restorationStore.record(for: session.tabID)?.phase == .loading(attempt) && attempt.scope == currentScope() }
            return restorationStore.record(for: session.tabID)?.attempt == nil
        }
        func settled(_ exit: AgentPersistedLoadExit, missingOrigin: AgentMissingPayloadOrigin? = nil, shouldApplyBindings: Bool = false) -> AgentW25PersistedLoadResult {
            w25_refreshSnapshotCache(for: session)
            if presenterIsCurrent(), let attempt, scope.sessions[attempt.scope.tabID] === session, currentScope() == attempt.scope {
                _ = restorationStore.settle(attempt, exit: exit, missingOrigin: missingOrigin)
            }
            scope.noteDirectoryStateChanged(for: session)
            w25_refreshSnapshotCache(for: session)
            return .init(
                outcome: .settled(exit: exit, missingOrigin: missingOrigin, shouldApplyBindings: shouldApplyBindings),
                bindingsSnapshot: w25BuildBindingsSnapshot(for: session, revision: baseRevision, restorationStore: restorationStore)
            )
        }
        func settleEarlyExit() -> AgentW25PersistedLoadResult {
            guard isOperationCurrent(), hydration != nil || scope.sessions[session.tabID] === session else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            if let hydrationToken {
                guard session.persistentSessionBindingIdentity == hydrationToken.transition.binding,
                      session.bindingTransitionGeneration == hydrationToken.transition.transitionGeneration
                else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            }
            guard !session.qualifiedRestorationReadiness.isCreating, !session.qualifiedRestorationReadiness.isAuthoritative else {
                return .init(outcome: .ignored, bindingsSnapshot: nil)
            }
            let targetScope = hydration?.writer.scope ?? scope
            guard !targetScope.isRetiring else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            let ownsBinding = hydration?.ownsBinding == true
            if let hydration, !ownsBinding, !targetScope.holdsPresentationIncarnation(of: hydration.writer.identity, session: session) {
                return .init(outcome: .ignored, bindingsSnapshot: nil)
            }
            if Task.isCancelled {
                if scope.sessions[session.tabID] === session, session.sourceItemsRevision != startRevision {
                    AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
                }
                session.recordRestorationInterrupted()
                return settled(.cancelled)
            }
            if let hydration, ownsBinding {
                if session.sourceItemsRevision != startRevision {
                    return AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .sourceRevisionSuperseded)
                        ? settled(.sourceRevisionSuperseded, shouldApplyBindings: true) : .init(outcome: .ignored, bindingsSnapshot: nil)
                }
                return AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed)
                    ? settled(.loadFailed) : .init(outcome: .ignored, bindingsSnapshot: nil)
            }
            let superseded = session.sourceItemsRevision != startRevision
            session.recordRestorationTerminal(superseded ? .sourceRevisionSuperseded : .loadFailed)
            session.hasLoadedPersistedState = true
            return settled(superseded ? .sourceRevisionSuperseded : .loadFailed, shouldApplyBindings: superseded)
        }

        let expectedSessionID = hydrationToken?.requestedSessionID
        if let hydration, !hydration.ownsBinding { return settleEarlyExit() }
        if suppressesPersistence { session.hasLoadedPersistedState = true; return settled(.persistenceSuppressed) }
        guard let workspace else {
            if expectedSessionID == nil {
                session.hasLoadedPersistedState = true
                scope.noteDirectoryStateChanged(for: session)
                w25_refreshSnapshotCache(for: session)
                return .init(outcome: .ignored, bindingsSnapshot: nil)
            }
            return settleEarlyExit()
        }
        guard let sessionID = expectedSessionID, let hydrationToken else {
            session.hasLoadedPersistedState = true
            scope.noteDirectoryStateChanged(for: session)
            w25_refreshSnapshotCache(for: session)
            return .init(outcome: .ignored, bindingsSnapshot: nil)
        }
        guard let hydration, hydration.ownsBinding, workspace.id == hydration.writer.identity.workspaceID else { return settleEarlyExit() }

        let request = AgentSessionHydrationRequest(
            workspace: workspace, tabID: session.tabID, sessionID: sessionID,
            resolvedDisplayName: resolvedDisplayName, hasPendingQuestionUI: session.hasPendingQuestionUI,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed, initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        )
        let missingOrigin = unavailableDocumentURL.map { AgentMissingPayloadOrigin(writer: hydration.writer.identity, workspace: workspace, document: $0) }
        let outcome = await AgentSessionHydrationRuntime.read(request, attempt: hydration, dataService: dataService)
        guard isOperationCurrent() else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
        if session.hasLoadedPersistedState, session.qualifiedRestorationReadiness.isAuthoritative, hydration.ownsBinding {
            return settled(.payloadApplied)
        }
        switch outcome {
        case .obsolete:
            return settleEarlyExit()
        case .sourceSuperseded:
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .sourceRevisionSuperseded) else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            return settled(.sourceRevisionSuperseded, shouldApplyBindings: true)
        case .localProjection:
            guard hydration.ownsBinding, session.sourceItemsRevision != startRevision else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            if scope.sessions[session.tabID] === session {
                AgentSessionTranscriptRefreshRuntime.refreshDerivedTranscriptState(for: session, reason: .liveMutation)
            }
            session.recordRestorationInterrupted()
            return settled(.cancelled)
        case .cancelled:
            guard hydration.isCurrent else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            session.recordRestorationInterrupted()
            return settled(.cancelled)
        case .missing:
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .missingPayload) else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            return settled(.missingPayload, missingOrigin: missingOrigin)
        case .failed:
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            return settled(.loadFailed)
        case let .payload(payload) where isOpeningFromLink
            && (payload.persistedSession.composeTabID ?? session.tabID != session.tabID
                || payload.persistedSession.workspaceID ?? workspace.id != workspace.id):
            guard AgentSessionHydrationRuntime.settleTerminal(hydration, reason: .loadFailed) else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            return settled(.loadFailed)
        case let .payload(payload):
            guard !session.hasLoadedPersistedState else { return .init(outcome: .ignored, bindingsSnapshot: nil) }
            let mayApply = !Task.isCancelled && presenterIsCurrent() && scope.sessions[session.tabID] === session
            if !mayApply, hydration.isCurrent { session.recordRestorationInterrupted(); return settled(.cancelled) }
            guard mayApply, hydration.writer.session === session, hydration.isCurrent,
                  payload.sessionID == hydrationToken.requestedSessionID, hydrationToken.transition.matches(session)
            else { return settleEarlyExit() }
            let selection = AgentSessionHydrationRuntime.selection(for: payload, availability: availability, codexDynamicModels: codexDynamicModels)
            guard AgentSessionHydrationRuntime.commit(
                payload, attempt: hydration, selection: selection,
                codexPolicy: codexCoordinator.selectionPolicy(forModelRaw: selection.modelRaw, includeGlobalFallback: true),
                indexedPlacement: ownerValidatedSessionIndex[payload.sessionID],
                codex: codexCoordinator, claude: claudeCoordinator, availableWorkflows: availableWorkflows
            ) else { return settleEarlyExit() }
            await w25PresentationDispatcher.flush()
            return settled(.payloadApplied)
        }
    }

    func w25ReconnectClaudeNativeSessionIfNeeded(
        _ session: AgentTabSession, baseRevision: Int, restorationStore: AgentTranscriptRestorationStore?
    ) async -> AgentW25ClaudeReconnectOutcome {
        let tabID = session.tabID
        guard session.operationAdmissionFailureMessage == nil, session.selectedAgent.usesClaudeNativeRuntime,
              session.runState.isActive, session.activeRunOwnership == nil
        else { return .init(recoveredFailure: false, tabID: tabID, bindingsSnapshot: nil) }
        let currency = session.persistentBindingTransitionToken()
        let expectedRunID = session.runID
        let expectedProviderSessionID = session.providerSessionID

        func recoverFailure(message: String) -> AgentW25ClaudeReconnectOutcome {
            guard session.operationAdmissionFailureMessage == nil, currency.matches(session),
                  scope.sessions[session.tabID] === session, session.selectedAgent.usesClaudeNativeRuntime,
                  session.runState.isActive, session.activeRunOwnership == nil,
                  session.runID == expectedRunID, session.providerSessionID == expectedProviderSessionID
            else { return .init(recoveredFailure: false, tabID: tabID, bindingsSnapshot: nil) }
            if session.items.last?.kind != .error || session.items.last?.text != message {
                session.appendItem(AgentChatItem.error(message, sequenceIndex: session.nextSequenceIndex))
            }
            session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
            session.setRunningStatus(nil, source: nil)
            session.waitingPrompt = nil
            session.runState = .idle
            session.isDirty = true
            AgentSessionPresentationRuntime.applyRunActivity(to: session, isActive: false)
            scope.persistence.scheduleSave(for: session)
            scope.mcp.handleObservedMCPStateChange(for: session)
            return .init(recoveredFailure: true, tabID: tabID, bindingsSnapshot: w25BuildBindingsSnapshot(for: session, revision: baseRevision, restorationStore: restorationStore))
        }

        guard let expectedRunID, let expectedProviderSessionID,
              !expectedProviderSessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return recoverFailure(message: "Claude reconnect failed because the prior runtime identity is unavailable.")
        }
        let outcome = await claudeCoordinator.ensureClaudeNativeSession(
            session: session, intent: .reconnect(runID: expectedRunID, providerSessionID: expectedProviderSessionID, currency: currency)
        )
        guard case let .failed(message) = outcome else { return .init(recoveredFailure: false, tabID: tabID, bindingsSnapshot: nil) }
        return recoverFailure(message: message)
    }

    func w25PreparedVisitBeginIntent(sessionID: UUID, owners: (any PreparedAgentSessionRuntimeRegistry)?) async -> UUID? {
        owners?.beginRuntimeVisitIntent(sessionID)
    }

    func w25PreparedVisitIsCurrent(sessionID: UUID, intent: UUID?, owners: (any PreparedAgentSessionRuntimeRegistry)?) async -> Bool {
        owners?.isRuntimeVisitIntentCurrent(sessionID, intent: intent) ?? true
    }

    func w25PreparedVisitHasRuntime(sessionID: UUID, owners: (any PreparedAgentSessionRuntimeRegistry)?) async -> Bool {
        owners?.hasPreparedRuntime(sessionID) == true
    }

    func w25PreparedVisitClaimAndRelease(
        sessionID: UUID, intent: UUID?, requiresIntent: Bool,
        owners: (any PreparedAgentSessionRuntimeRegistry)?, onQueueResume: @escaping @Sendable () async -> Void
    ) async -> AgentW25PreparedVisitOutcome {
        guard let owners, owners.hasPreparedRuntime(sessionID) else { return .noPreparedRuntime }
        if requiresIntent, intent == nil { return .claimRejected }
        guard owners.claimPreparedRuntimeVisit(sessionID) else { return .claimRejected }
        defer { owners.finishPreparedRuntimeVisit(sessionID) }
        if await owners.releasePreparedOversightOwnerForVisit(sessionID: sessionID, preparingReplacement: false) { return .released }
        owners.queuePreparedRuntimeVisit(sessionID, intent: intent) { await onQueueResume() }
        return .queuedForRetry
    }

    func w25EnsureSessionPostLoadState(session: AgentTabSession, reconnectActiveProviders: Bool) async -> (needsLoad: Bool, shouldReconnectCodex: Bool, shouldReconnectClaude: Bool) {
        let canReconnect = reconnectActiveProviders && session.pendingHandoff.providerSwitchDelivery == nil
            && session.operationAdmissionFailureMessage == nil && session.runState.isActive
        return (!session.hasLoadedPersistedState, canReconnect && session.selectedAgent == .codexExec, canReconnect && session.selectedAgent.usesClaudeNativeRuntime)
    }

    func w25ReconnectCodexIfNeeded(session: AgentTabSession) async {
        guard session.pendingHandoff.providerSwitchDelivery == nil, session.operationAdmissionFailureMessage == nil,
              session.selectedAgent == .codexExec, session.runState.isActive
        else { return }
        await codexCoordinator.ensureCodexNativeSession(session: session)
    }

    func w25CheckStashedCarrierRuntimeEligibility(sessionID: UUID, workspaceID: UUID, owners: (any PreparedAgentSessionRuntimeRegistry)?) async -> Bool {
        guard owners?.hasPreparedRuntime(sessionID) != true,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              case .unavailable(.absent) = scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID)
        else { return false }
        return true
    }

    func w25CheckSessionReadyNoID(tabID: UUID, session: AgentTabSession) async -> Bool {
        scope.sessions[tabID] === session && session.operationAdmissionFailureMessage == nil
    }

    func w25CheckRouteExistingSession(
        tabID: UUID, sessionID: UUID, workspaceLink: Bool,
        fallbackWorkspaceSessionID: UUID?, owners: (any PreparedAgentSessionRuntimeRegistry)?
    ) async -> AgentW25RouteExistingSessionCheck {
        let currentBinding = scope.sessions[tabID]?.activeAgentSessionID ?? fallbackWorkspaceSessionID
        if currentBinding == sessionID, workspaceLink, let session = scope.sessions[tabID], session.hasLoadedPersistedState {
            return .finishWorkspaceLink(ready: owners?.hasPreparedRuntime(sessionID) != true && session.activeAgentSessionID == sessionID && session.permitsBoundOperationAndSave)
        }
        if currentBinding == sessionID, !workspaceLink { return .ensureExistingReady }
        if let existing = scope.sessions[tabID], existing.runState.isActive { return .blockedByActiveRun }
        return .proceedToRebind
    }

    func w25CheckRouteBoundReady(
        tabID: UUID, session: AgentTabSession, sessionID: UUID,
        owners: (any PreparedAgentSessionRuntimeRegistry)?, requireNoPreparedRuntime: Bool
    ) async -> Bool {
        if requireNoPreparedRuntime, owners?.hasPreparedRuntime(sessionID) == true { return false }
        return scope.sessions[tabID] === session && session.activeAgentSessionID == sessionID && session.permitsBoundOperationAndSave
    }

    func w25BeginRouteBindingTransition(session: AgentTabSession, tabID: UUID, workspaceID: UUID) async -> AgentW25RouteTransitionBeginResult {
        if session.isDirty, !session.composerState.recoveredQueue.isEmpty {
            guard case .success = await scope.persistence.flushSaveRequired(for: tabID, workspaceID: workspaceID),
                  scope.sessions[tabID] === session
            else { return .init(status: .flushSaveFailed) }
        }
        let previousReadiness = session.permitsBoundOperationAndSave ? session.qualifiedRestorationReadiness : nil
        let membership = scope.membership(of: session)?.identity
        let generation = session.beginPersistentBindingTransition()
        w25_refreshSnapshotCache(for: session)
        return .init(status: .started(
            previousReadiness: previousReadiness, transitionGeneration: generation,
            transitionToken: session.persistentBindingTransitionToken(),
            membership: membership,
            hasPendingQuestionUI: session.hasPendingQuestionUI,
            isCompressedHistoryRevealed: session.isCompressedHistoryRevealed,
            initialPerformanceSnapshot: session.transcriptPerformanceSnapshot
        ))
    }

    func w25FinishRouteBindingTransition(
        session: AgentTabSession, generation: UInt64, previousReadiness: AgentSessionRestorationReadiness?,
        transitionToken: AgentPersistentBindingTransitionToken,
        membership: AgentSessionRuntimeStore.MembershipIdentity?,
        workspaceMatches: Bool, carrierSessionID: UUID?
    ) async {
        session.finishPersistentBindingTransition(generation: generation)
        let membershipMatches = membership.map { scope.holds($0, for: session) } ?? (scope.sessions[session.tabID] === session)
        if membershipMatches,
           let previousReadiness, previousReadiness.isAuthoritative, transitionToken.matches(session),
           session.restorationReadiness == .unbound, workspaceMatches, carrierSessionID == transitionToken.binding?.sessionID
        {
            await w25RestoreReadinessAfterRefusedTransition(previousReadiness, session: session, expectedTransition: transitionToken)
        }
        if scope.sessions[session.tabID] === session {
            w25_refreshSnapshotCache(for: session)
        }
    }

    func w25CompleteRouteActivationHydration(
        session: AgentTabSession, payload: AgentSessionHydrationPayload, tabID: UUID, sessionID: UUID,
        workspaceLink: Bool, transitionGeneration: UInt64, transitionToken: AgentPersistentBindingTransitionToken,
        availability: AgentModelCatalog.AvailabilityContext, codexDynamicModels: [CodexAppServerClient.RemoteModel],
        indexedPlacement: AgentSessionIndexEntry?, availableWorkflows: [AgentWorkflowDefinition],
        owner: AgentWorkspaceSessionIndexStore.SessionIndexOwner?, restorationStore: AgentTranscriptRestorationStore,
        owners: (any PreparedAgentSessionRuntimeRegistry)?, baseRevision: Int
    ) async -> AgentW25RouteHydrationCommitResult {
        if workspaceLink, owners?.hasPreparedRuntime(sessionID) == true { return .init(status: .blockedByPreparedRuntime, bindingsSnapshot: nil) }
        if workspaceLink, session.bindingTransitionInProgress {
            guard transitionToken.matches(session), session.activeAgentSessionID == sessionID else { return .init(status: .failed, bindingsSnapshot: nil) }
            session.finishPersistentBindingTransition(generation: transitionGeneration)
        }
        w25ResetSessionForRouteActivation(session)
        guard let binding = session.persistentSessionBindingIdentity else { return .init(status: .failed, bindingsSnapshot: nil) }
        let hydrationToken = AgentPersistedHydrationCommitToken(transition: session.persistentBindingTransitionToken(), requestedSessionID: binding.sessionID)
        guard let hydration = AgentSessionHydrationRuntime.Attempt.capture(session, in: scope, transition: hydrationToken.transition) else {
            return .init(status: .failed, bindingsSnapshot: nil)
        }
        let presentationScope = owner.map {
            AgentSessionPresentationScope(
                owner: $0, tabID: session.tabID, sessionIdentity: ObjectIdentifier(session),
                binding: session.persistentSessionBindingIdentity, bindingTransitionGeneration: session.bindingTransitionGeneration
            )
        }
        let routeAttempt = presentationScope.map {
            restorationStore.admit(in: $0, commitToken: hydrationToken, sourceItemsRevision: session.sourceItemsRevision, retriedAttemptID: nil)
        }
        let selection = AgentSessionHydrationRuntime.selection(for: payload, availability: availability, codexDynamicModels: codexDynamicModels)
        guard hydration.writer.session === session, hydration.isCurrent,
              payload.sessionID == hydrationToken.requestedSessionID, hydrationToken.transition.matches(session),
              AgentSessionHydrationRuntime.commit(
                  payload, attempt: hydration, selection: selection,
                  codexPolicy: codexCoordinator.selectionPolicy(forModelRaw: selection.modelRaw, includeGlobalFallback: true),
                  indexedPlacement: indexedPlacement, codex: codexCoordinator, claude: claudeCoordinator, availableWorkflows: availableWorkflows
              )
        else { return .init(status: .failed, bindingsSnapshot: nil) }
        if let routeAttempt { _ = restorationStore.settle(routeAttempt, exit: .payloadApplied, missingOrigin: nil) }
        let finishReady = workspaceLink && owners?.hasPreparedRuntime(sessionID) != true
            && scope.sessions[tabID] === session && session.activeAgentSessionID == sessionID && session.permitsBoundOperationAndSave
        let settledAttempt = routeAttempt ?? AgentPersistedLoadAttempt(
            scope: AgentSessionPresentationScope(
                owner: owner ?? .init(workspaceID: nil, activationEpoch: 0), tabID: session.tabID,
                sessionIdentity: ObjectIdentifier(session), binding: session.persistentSessionBindingIdentity,
                bindingTransitionGeneration: session.bindingTransitionGeneration
            ),
            attemptID: UUID(), sourceItemsRevision: session.sourceItemsRevision, commitToken: hydrationToken
        )
        return .init(
            status: .committed(attempt: settledAttempt, finishWorkspaceLinkReady: finishReady),
            bindingsSnapshot: w25BuildBindingsSnapshot(for: session, revision: baseRevision, restorationStore: restorationStore)
        )
    }

    private func w25ResetSessionForRouteActivation(_ session: AgentTabSession) {
        session.persistedLoadTask?.cancel()
        session.persistedLoadTask = nil
        session.hasLoadedPersistedState = false
        session.parentSessionID = nil
        session.createdByOverseerSessionID = nil
        session.ownedSubagentOf = nil
        session.organizationalParentID = nil
        session.delegationScopeID = nil
        session.setItemsSilently([], reason: .routeActivation)
        session.clearDerivedTranscriptCaches()
        session.hasSentFirstMessage = false
        session.nextSequenceIndex = 0
        session.runState = .idle
        session.clearClaudeReasoningStatus(clearDisplayedStatus: true)
        session.setRunningStatus(nil, source: nil)
        session.activeAgentRunStartedAt = nil
        session.deferredActiveAgentRunTimerRollback = nil
        session.originWorkflowID = nil
        session.originWorkflowDisplayName = nil
        session.lastRunStartedAt = nil
        session.waitingPrompt = nil
        session.pendingAskUser = nil
        session.pendingUserInputRequest = nil
        session.clearPendingApprovals()
        if session.hasActiveCodexHookGateOperation { session.resetCodexHookGateBinding() }
        session.pendingPermissionsRequest = nil
        session.pendingMCPElicitationRequest = nil
        session.pendingApplyEditsReview = nil
        scope.installedInteractions?.cancelPendingWorktreeMergeReview(for: session, reason: "Session reset")
        session.queuedUserInputRequests.removeAll()
        session.queuedMCPElicitationRequests.removeAll()
        session.pendingInstructions.removeAll()
        if session.composerState.recoveredQueue.isEmpty {
            session.pendingFileAttachments.removeAll()
            session.pendingTaggedFileAttachments.removeAll()
        }
        session.pendingTurnRuntimeAnchors.removeAll()
        session.agentMessageRuntimeFootersByItemID.removeAll()
        session.providerSessionID = nil
        session.providerCleanupHandle = nil
        session.providerTokenUsageByTurn.removeAll()
        session.automationTurnAudit.removeAll()
        session.lastUserMessageAt = nil
        session.isDirty = false
    }
}
