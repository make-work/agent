import Foundation
import RepoPromptACPProviders
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    nonisolated var w25CurrentUnsentTextStore: AgentUnsentTextStore {
        scope.currentUnsentTextStore
    }

    func w25EffectiveWorkflowAvailability(
        _ workflow: AgentWorkflowDefinition, session: AgentTabSession?
    ) -> AgentWorkflowAvailability {
        .current(workflow, routeToolSupport: effectiveWorkflowRouteToolSupport, sessionPolicy: session?.workflowSessionPolicy ?? .init())
    }

    func w25EffectiveWorkflowAvailability(_ workflow: AgentWorkflowDefinition, tabID: UUID?) async -> AgentWorkflowAvailability {
        w25EffectiveWorkflowAvailability(workflow, session: tabID.flatMap { scope.sessions[$0] })
    }

    nonisolated static func w25IsCodexHookApprovalStrictModeEnabled(workspaceID: UUID?) -> Bool {
        guard let workspaceID else { return true }
        return GlobalSettingsStore.sharedSessionSettings().codexHookApprovalStrictModeEnabled(workspaceID: workspaceID)
    }

    func w25CodexRememberedApprovalAllowed(tabID: UUID?) -> Bool {
        tabID.flatMap { scope.sessions[$0] }?.codexControllerFeatureState?.computerUseEnabled != true
    }

    func w25RunInteractionSessionSnapshot(tabID: UUID?) -> AgentRunInteractionSessionSnapshot? {
        guard let session = tabID.flatMap({ scope.sessions[$0] }) else { return nil }
        return AgentRunInteractionSessionSnapshot(
            activeRunID: session.runID,
            activeAgentSessionID: session.activeAgentSessionID,
            activeRunAttemptID: session.activeRunAttemptID,
            latestUserSequenceIndex: session.items.last(where: { $0.kind == .user })?.sequenceIndex
        )
    }

    func w25RunInteractionSessionSnapshotCommand(tabID: UUID?) async -> AgentRunInteractionSessionSnapshot? {
        w25RunInteractionSessionSnapshot(tabID: tabID)
    }

    func w25SessionOwnsOracleBackground(
        tabID: UUID, sessionID: UUID, bindingGeneration: UUID, workspaceID: UUID, bindingWorkspaceID: UUID?
    ) async -> Bool {
        let binding = AgentPersistentSessionBindingIdentity(
            tabID: tabID, sessionID: sessionID, generation: bindingGeneration, workspaceID: bindingWorkspaceID
        )
        guard let session = scope.sessions[tabID] else { return false }
        return session.oracleBackgroundOwner == .init(workspaceID: workspaceID, binding: binding)
            && session.persistentSessionBindingIdentity == binding
    }

    struct W25OracleBackgroundTarget {
        let workspaceID: UUID
        let tabID: UUID
        let sessionID: UUID
        let bindingWorkspaceID: UUID?
        let bindingGeneration: UUID
        let epoch: UUID
        let sessionIdentity: ObjectIdentifier
        let parentTerminalCommitID: UUID?

        init(owner: OracleBackgroundInvocationRegistry.Owner, epoch: UUID, sessionIdentity: ObjectIdentifier, parentTerminalCommitID: UUID?) {
            workspaceID = owner.workspaceID
            tabID = owner.binding.tabID
            sessionID = owner.binding.sessionID
            bindingWorkspaceID = owner.binding.workspaceID
            bindingGeneration = owner.binding.generation
            self.epoch = epoch
            self.sessionIdentity = sessionIdentity
            self.parentTerminalCommitID = parentTerminalCommitID
        }

        var owner: OracleBackgroundInvocationRegistry.Owner {
            .init(workspaceID: workspaceID, binding: .init(
                tabID: tabID, sessionID: sessionID, generation: bindingGeneration, workspaceID: bindingWorkspaceID
            ))
        }
    }

    private func w25OracleBackgroundSession(
        tabID: UUID?, workspaceID: UUID?, liveEpochs: [OracleBackgroundInvocationRegistry.Owner: UUID]
    ) -> (AgentTabSession, OracleBackgroundInvocationRegistry.Owner, UUID)? {
        guard let tabID, let session = scope.sessions[tabID], !session.runState.isActive,
              session.activeRunAttemptID == nil, !session.bindingTransitionInProgress,
              let owner = session.oracleBackgroundOwner,
              session.persistentSessionBindingIdentity == owner.binding,
              workspaceID == owner.workspaceID, let epoch = liveEpochs[owner]
        else { return nil }
        return (session, owner, epoch)
    }

    func w25ComposerOracleBackgroundCancelTarget(
        tabID: UUID?, workspaceID: UUID?, liveEpochs: [OracleBackgroundInvocationRegistry.Owner: UUID],
        isEpochCurrent: (OracleBackgroundInvocationRegistry.Owner, UUID) -> Bool
    ) -> OracleBackgroundCancelTarget? {
        guard let (session, owner, epoch) = w25OracleBackgroundSession(tabID: tabID, workspaceID: workspaceID, liveEpochs: liveEpochs),
              isEpochCurrent(owner, epoch) else { return nil }
        return .init(owner: owner, epoch: epoch, session: session, parentTerminalCommitID: session.lastTerminalCommitRevision?.commitID)
    }

    func w25ComposerOracleBackgroundCancelTargetCommand(
        tabID: UUID?, workspaceID: UUID?, epochsByBindingGeneration: [UUID: UUID],
        isEpochCurrent: @Sendable (W25OracleBackgroundTarget) async -> Bool
    ) async -> W25OracleBackgroundTarget? {
        guard let tabID, let owner = scope.sessions[tabID]?.oracleBackgroundOwner,
              let epoch = epochsByBindingGeneration[owner.binding.generation],
              let (session, _, _) = w25OracleBackgroundSession(tabID: tabID, workspaceID: workspaceID, liveEpochs: [owner: epoch])
        else { return nil }
        let target = W25OracleBackgroundTarget(
            owner: owner, epoch: epoch, sessionIdentity: ObjectIdentifier(session), parentTerminalCommitID: session.lastTerminalCommitRevision?.commitID
        )
        guard await isEpochCurrent(target),
              w25OracleBackgroundSession(tabID: tabID, workspaceID: workspaceID, liveEpochs: [owner: epoch])?.0 === session,
              session.lastTerminalCommitRevision?.commitID == target.parentTerminalCommitID else { return nil }
        return target
    }

    func w25CancelOracleBackground(
        _ target: W25OracleBackgroundTarget,
        isEpochCurrent: @Sendable (W25OracleBackgroundTarget) async -> Bool
    ) async -> Bool {
        guard await isEpochCurrent(target),
              let (session, owner, _) = w25OracleBackgroundSession(
                  tabID: target.owner.binding.tabID, workspaceID: target.owner.workspaceID, liveEpochs: [target.owner: target.epoch]
              ),
              owner == target.owner, ObjectIdentifier(session) == target.sessionIdentity,
              session.lastTerminalCommitRevision?.commitID == target.parentTerminalCommitID,
              let drain = scope.installedInteractions?.closeOracleBackground(for: session)
        else { return false }
        _ = await OracleBackgroundInvocationRegistry.awaitDrain(drain, timeout: 30)
        return true
    }

    func w25ComposerRunCancelTarget(tabID: UUID?) -> AgentRunCancelTarget? {
        guard let tabID, let session = scope.sessions[tabID] else { return nil }
        let canWithdraw = session.composerStartCancellation?.canWithdraw(on: session) == true
        guard canWithdraw || (session.runState.isActive && session.runState != .waitingForUser && session.runID != nil) else { return nil }
        return .capture(tabID: tabID, session: session)
    }

    func w25ComposerRunCancelTargetCommand(tabID: UUID?) async -> AgentRunCancelTarget? {
        w25ComposerRunCancelTarget(tabID: tabID)
    }

    func w25ComposerSessionSnapshotCommand(tabID: UUID) async -> AgentComposerSessionSnapshot? {
        w25ComposerSessionSnapshot(tabID: tabID)
    }

    func w25ComposerSessionSnapshot(tabID: UUID, session explicitSession: AgentTabSession? = nil) -> AgentComposerSessionSnapshot? {
        guard let session = explicitSession ?? scope.sessions[tabID] else { return nil }
        return AgentComposerSessionSnapshot(
            tabID: session.tabID,
            selectedAgent: session.selectedAgent,
            selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            runState: session.runState,
            isMCPControlledOrOriginated: session.isMCPOriginated || session.mcpControlContext != nil,
            imageAttachmentNotice: session.imageAttachmentNotice,
            pendingFileAttachments: session.pendingFileAttachments,
            pendingTaggedFileAttachments: session.pendingTaggedFileAttachments,
            permissionProfile: session.permissionProfile,
            parentSessionID: session.parentSessionID,
            autoEditEnabled: session.autoEditEnabled,
            draftText: session.draftText,
            hasSelectedWorkflow: session.selectedWorkflow != nil,
            acpModelParameterSelections: session.acpModelParameterSelections,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isCodexComputerUseArmed: session.isCodexComputerUseArmed,
            isCodexComputerUseBusy: session.codexComputerUseArmingRequestID != nil
                || !session.codexComputerUseOwnershipTransitionHolds.isEmpty,
            hasComposerStartCancellation: session.composerStartCancellation != nil,
            operationAdmissionFailureMessage: session.operationAdmissionFailureMessage,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            isOwnedByCurrentViewModel: scope.sessions[session.tabID] === session,
            claudeEffortLevel: claudeCoordinator.displayedClaudeEffortLevel(for: session),
            canQueueWhileRunning: w25CanQueueComposerMessage(for: session),
            returnMustWait: w25ReturnMustWait(for: session),
            queuedMessages: session.userQueuedComposerMessages { w25CanPromoteQueuedComposerMessage($0, for: session) },
            shownPick: scope.handoff.shownPick(for: session)
        )
    }

    func w25ComputerUseComposerProps(session: AgentTabSession?) -> AgentComputerUseComposerProps {
        guard let session else { return .hidden }
        return Self.w25ComputerUseComposerProps(
            isVisible: session.selectedAgent == .codexExec && session.parentSessionID == nil
                && scope.sessions[session.tabID] === session && !session.bindingTransitionInProgress,
            isOn: session.isCodexComputerUseArmed,
            isBusy: session.codexComputerUseArmingRequestID != nil || !session.codexComputerUseOwnershipTransitionHolds.isEmpty
        )
    }

    nonisolated static func w25ComputerUseComposerProps(isVisible: Bool, isOn: Bool, isBusy: Bool) -> AgentComputerUseComposerProps {
        isVisible ? .init(isVisible: true, isOn: isOn, isBusy: isBusy) : .hidden
    }

    func w25ACPModelParameterControls(
        session: AgentTabSession?, selectedAgent: AgentProviderKind, selectedModelRaw: String,
        openCodeModelParameterObservation: OpenCodeACPModelParameterSnapshot?, fallbackWorkspacePath: String?
    ) -> [AgentComposerModelParameterControlProps] {
        Self.w25ACPModelParameterControls(
            worktreeBindings: session?.worktreeBindings,
            persistedSelections: session?.acpModelParameterSelections ?? [],
            selectedAgent: selectedAgent,
            selectedModelRaw: selectedModelRaw,
            openCodeModelParameterObservation: openCodeModelParameterObservation,
            fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    nonisolated static func w25ACPModelParameterControls(
        worktreeBindings: [AgentSessionWorktreeBinding]?,
        persistedSelections: [ACPModelParameterSelection],
        selectedAgent: AgentProviderKind,
        selectedModelRaw: String,
        openCodeModelParameterObservation: OpenCodeACPModelParameterSnapshot?,
        fallbackWorkspacePath: String?
    ) -> [AgentComposerModelParameterControlProps] {
        guard let providerID = selectedAgent.acpProviderID else { return [] }
        let workspacePath: String?
        do {
            workspacePath = try worktreeBindings.map {
                try AgentWorktreeRuntimeWorkspaceResolver.effectiveWorkspacePath(bindings: $0, fallbackWorkspacePath: fallbackWorkspacePath)
            } ?? fallbackWorkspacePath
        } catch {
            // A failed authority lookup is not a successful OpenCode lookup in the nil-workspace context.
            guard providerID != .openCode else { return [] }
            workspacePath = nil
        }
        let savedSelections = ACPModelParameterResolver.effectiveSelections(
            providerID: providerID, selectedModelRaw: selectedModelRaw, persistedSelections: persistedSelections
        )
        let resolved = ACPModelParameterResolver.resolve(
            providerID: providerID,
            selectedModelRaw: selectedModelRaw,
            persistedSelections: persistedSelections,
            workspacePath: workspacePath,
            openCodeParameters: providerID == .openCode ? openCodeModelParameterObservation : nil
        )
        return resolved.map { parameter in
            .init(
                providerID: providerID,
                kind: parameter.definition.kind,
                baseModelRaw: parameter.baseModelRaw,
                configID: parameter.definition.configID,
                displayName: parameter.definition.displayName,
                selectedValueRaw: parameter.selectedChoice.rawValue,
                savedValueRaw: savedSelections.last {
                    $0.identity == ACPModelParameterIdentity(providerID: providerID, baseModelRaw: parameter.baseModelRaw, kind: parameter.definition.kind)
                }?.valueRaw,
                selectedDisplayName: parameter.selectedChoice.displayName,
                choices: parameter.definition.choices,
                openCodeDiscoveryKey: providerID == .openCode ? openCodeModelParameterObservation?.key : nil
            )
        }
    }

    func w25ACPModelParameterControlsCommand(
        tabID: UUID?, selectedAgent: AgentProviderKind, selectedModelRaw: String,
        observation: OpenCodeACPModelParameterSnapshot?, fallbackWorkspacePath: String?
    ) async -> [AgentComposerModelParameterControlProps] {
        w25ACPModelParameterControls(
            session: tabID.flatMap { scope.sessions[$0] }, selectedAgent: selectedAgent, selectedModelRaw: selectedModelRaw,
            openCodeModelParameterObservation: observation, fallbackWorkspacePath: fallbackWorkspacePath
        )
    }

    func w25MakeComposerSubmitTarget(
        tabID: UUID?, session: AgentTabSession?, activationAllowsSubmission: Bool, workspaceSwitchInFlight: Bool,
        allowsMaterialization: Bool, initialStartLocation: (UUID) -> AgentInitialStartLocation?,
        carrierSessionID: (UUID) -> UUID?, materialize: (UUID) -> AgentTabSession?
    ) -> AgentComposerSubmitTarget? {
        guard let tabID, activationAllowsSubmission else { return nil }
        let expectedInitialStartLocation = initialStartLocation(tabID)
        guard !workspaceSwitchInFlight || (expectedInitialStartLocation ?? .local) != .local else { return nil }
        guard let resolvedSession = session ?? scope.sessions[tabID]
            ?? (allowsMaterialization && carrierSessionID(tabID) == nil ? materialize(tabID) : nil) else { return nil }
        return w25SubmitTarget(
            tabID: tabID, resolvedSession: resolvedSession,
            carrierSessionID: carrierSessionID(tabID),
            expectedInitialStartLocation: expectedInitialStartLocation
        )
    }

    func w25MakeComposerSubmitTargetCommand(
        tabID: UUID?, activationAllowsSubmission: Bool, workspaceSwitchInFlight: Bool,
        initialStartLocation: AgentInitialStartLocation?, carrierSessionID: UUID?
    ) async -> AgentComposerSubmitTarget? {
        // Session materialization is presenter-owned. This command only admits an existing editor.
        w25MakeComposerSubmitTarget(
            tabID: tabID, session: nil, activationAllowsSubmission: activationAllowsSubmission,
            workspaceSwitchInFlight: workspaceSwitchInFlight, allowsMaterialization: false,
            initialStartLocation: { _ in initialStartLocation }, carrierSessionID: { _ in carrierSessionID }, materialize: { _ in nil }
        )
    }

    private func w25SubmitTarget(
        tabID: UUID, resolvedSession: AgentTabSession, carrierSessionID: UUID?, expectedInitialStartLocation: AgentInitialStartLocation?
    ) -> AgentComposerSubmitTarget? {
        guard resolvedSession.operationAdmissionFailureMessage == nil,
              !resolvedSession.isComposerSubmissionInFlight,
              !resolvedSession.isPreparingInitialWorktree,
              !resolvedSession.isChangingExecutionLocation
        else { return nil }
        let expectedSourceAgentSessionID = resolvedSession.activeAgentSessionID ?? carrierSessionID
        let route: AgentComposerSubmitTarget.Route
        let writerIdentity: AgentSessionRuntimeStore.WriterIdentity?
        let hasLinkedSession = carrierSessionID != nil
        if hasLinkedSession {
            guard let sessionID = expectedSourceAgentSessionID,
                  case let .unique(writer) = scope.store.resolveWriter(sessionID: sessionID), writer.scope === scope,
                  let command = try? writer.admitCommand(.restored).get(),
                  command.writer.session === resolvedSession else { return nil }
            writerIdentity = command.identity
            route = .existingAgentSession
        } else {
            guard expectedSourceAgentSessionID == nil else { return nil }
            guard !resolvedSession.runState.isActive,
                  resolvedSession.runID == nil,
                  resolvedSession.activeRunAttemptID == nil
            else { return nil }
            writerIdentity = nil
            route = .createAgentSessionFromSourceTab
        }

        let expectedRunState = resolvedSession.runState
        let expectedRunID = resolvedSession.runID
        let expectedRunAttemptID = resolvedSession.activeRunAttemptID
        guard !expectedRunState.isActive || expectedRunID != nil else { return nil }
        return AgentComposerSubmitTarget(
            tabID: tabID,
            route: route,
            expectedSourceTabSessionIdentity: ObjectIdentifier(resolvedSession),
            expectedSourceAgentSessionID: expectedSourceAgentSessionID,
            expectedPersistentBindingIdentity: resolvedSession.persistentSessionBindingIdentity,
            expectedBindingTransitionGeneration: resolvedSession.bindingTransitionGeneration,
            expectedRunState: expectedRunState,
            expectedRunID: expectedRunID,
            expectedRunAttemptID: expectedRunAttemptID,
            expectedSubmissionToken: resolvedSession.composerSubmissionToken,
            expectedInitialStartLocation: expectedInitialStartLocation,
            expectedWriterIdentity: writerIdentity
        )
    }

    // MARK: - Drafts and attachments

    func w25OpenUnsentText(workspaceID: UUID?, workflowsByID: [String: AgentWorkflowDefinition]) async {
        let drafts = scope.drafts
        await drafts.openUnsentTextCommand(in: workspaceID, workflow: { workflowsByID[$0] }, locate: { [weak self] in
            await self?.w25UnsentTextLocation(workspaceID: workspaceID)
        })
    }

    private func w25UnsentTextLocation(workspaceID: UUID?) async -> WorkspaceSessionLocation? {
        guard let workspaceID, let composition = scope.persistence.composition, !composition.isSuppressed(),
              let workspace = await composition.readWorkspace(withID: workspaceID), !workspace.isEphemeral else { return nil }
        return WorkspaceSessionLocation(workspace, root: AgentSessionDataService.defaultWorkspaceRootURL())
    }

    func w25RestoreComposerDraft(
        tabID: UUID, text: String, message: String, strategy: AgentDraftRestorationStrategy, operation: AgentComposerDraftRestorationOperation?,
        onlyIn chat: (sessionID: UUID, workspaceID: UUID)? = nil,
        publish: @Sendable (UUID, String, AgentComposerDraftRestorationEvent) -> Void
    ) {
        if let chat, !w25TabHolds(chat.sessionID, in: chat.workspaceID, tabID: tabID) { return }
        let outcome = scope.drafts.performRestoreDraft(
            tabID: tabID, text: text, message: message, strategy: .init(strategy), operation: operation.map(AgentSessionDraftRuntime.RestorationOperationPayload.init)
        )
        if !outcome.draft.hadRuntime { publish(tabID, outcome.draft.previousText, outcome.event) }
    }

    func w25RestoreRejectedManualSubmissionComposerState(
        tabID: UUID, session: AgentTabSession, draftText: String, attachments: [AgentFileAttachment], taggedFiles: [AgentTaggedFileAttachment],
        workflow: AgentWorkflowDefinition?, workflowMutationGeneration: UInt64?, message: String,
        originalScope: AgentSessionRuntimeStore.Scope?, publishWorkflow: @Sendable (AgentWorkflowDefinition?) -> Void
    ) -> Bool {
        let owner = originalScope ?? scope
        guard tabID == session.tabID, owner.drafts.restoreRejectedSubmission(
            session: session, draftText: draftText, attachments: attachments, taggedFiles: taggedFiles,
            workflow: workflow, workflowMutationGeneration: workflowMutationGeneration, message: message
        ) else { return false }
        if owner === scope { publishWorkflow(session.selectedWorkflow) }
        return true
    }

    nonisolated func w25EnqueueDraftOp(
        _ op: @escaping @AgentSessionActor @Sendable (AgentSessionRuntimeHost) -> Void
    ) {
        let shouldSchedule = w25SnapshotCache.withLockUnchecked { cache -> Bool in
            cache.pendingDraftOps.append(op)
            guard !cache.isDraftDrainScheduled else { return false }
            cache.isDraftDrainScheduled = true
            return true
        }
        if shouldSchedule {
            // Until this has run, the operations can hold the only copy of a message.
            Task { @AgentSessionActor in
                self.w25DrainPendingDraftOps()
            }
        }
    }

    func w25DrainPendingDraftOps() {
        // An operation can lead back here. What was queued behind it still has to wait for it.
        guard !w25Aux.isDrainingDraftOps else { return }
        w25Aux.isDrainingDraftOps = true
        defer { w25Aux.isDrainingDraftOps = false }
        while true {
            let batch = w25SnapshotCache.withLockUnchecked { cache -> [@AgentSessionActor @Sendable (AgentSessionRuntimeHost) -> Void] in
                if cache.pendingDraftOps.isEmpty {
                    cache.isDraftDrainScheduled = false
                    return []
                }
                let ops = cache.pendingDraftOps
                cache.pendingDraftOps.removeAll(keepingCapacity: true)
                return ops
            }
            guard !batch.isEmpty else { return }
            for op in batch {
                op(self)
            }
        }
    }

    func w25RefreshTabSnapshot(for tabID: UUID, session: AgentTabSession? = nil) -> W25TabSessionSnapshot? {
        w25DrainPendingDraftOps()
        guard let liveSession = session ?? scope.sessions[tabID] else { return nil }
        w25_refreshSnapshotCache(for: liveSession)
        return w25_cachedTabSnapshot(for: liveSession.tabID)
    }

    func w25StoreDraftText(tabID: UUID, text: String, acknowledgingThrough sequence: UInt64, publish: @Sendable (UUID, String) -> Void) {
        let outcome = scope.drafts.performStoreDraft(tabID: tabID, text: text, acknowledgingThrough: sequence)
        w25ClearOptimisticDraft(ifMatching: .init(text: text, restorationSequence: sequence), for: tabID)
        if let session = scope.sessions[tabID] {
            w25_refreshSnapshotCache(for: session)
        }
        if !outcome.hadRuntime { publish(tabID, outcome.previousText) }
    }

    func w25AcknowledgeDraftLedger(tabID: UUID, through sequence: UInt64) {
        scope.drafts.ledger.acknowledge(tabID: tabID, through: sequence)
    }

    func w25DraftPresentation(tabID: UUID) -> (agent: AgentProviderKind, workflow: AgentWorkflowDefinition?)? {
        scope.sessions[tabID].map { ($0.selectedAgent, $0.selectedWorkflow) }
    }

    nonisolated static func w25ImageAttachmentBlockReason(tabID: UUID?, agent: AgentProviderKind) -> AgentImageAttachmentBlockReason? {
        AgentImageAttachmentGuard.blockReason(hasTab: tabID != nil, providerSupportsImages: agent.acceptsFileAttachments, providerName: agent.displayName)
    }

    struct W25AttachmentIntakeFence {
        let identity: ObjectIdentifier
        let tabID: UUID
        let sessionID: UUID?
        let workspaceID: UUID?
        let bindingGeneration: UUID?
        let generation: UInt64

        var binding: AgentPersistentSessionBindingIdentity? {
            guard let sessionID, let bindingGeneration else { return nil }
            return .init(tabID: tabID, sessionID: sessionID, generation: bindingGeneration, workspaceID: workspaceID)
        }
    }

    private func w25AttachmentFence(_ session: AgentTabSession) -> W25AttachmentIntakeFence {
        let binding = session.persistentSessionBindingIdentity
        return .init(
            identity: ObjectIdentifier(session), tabID: binding?.tabID ?? session.tabID, sessionID: binding?.sessionID,
            workspaceID: binding?.workspaceID, bindingGeneration: binding?.generation, generation: session.bindingTransitionGeneration
        )
    }

    struct W25AttachmentIntakeHold {
        let fence: W25AttachmentIntakeFence
        let release: AsyncStream<Void>.Continuation
    }

    func w25AcquireAttachmentIntakeHold(tabID: UUID, original: AgentTabSession?, preparedFence: W25AttachmentIntakeFence?) -> W25AttachmentIntakeHold? {
        // This file belongs to the next draft if a message was sent just before.
        w25DrainPendingDraftOps()
        guard let session = original ?? scope.sessions[tabID],
              scope.sessions[tabID] === session || scope.drafts.isLeaving(session) else { return nil }
        let fence = w25AttachmentFence(session)
        if let preparedFence,
           preparedFence.identity != fence.identity || preparedFence.binding != fence.binding || preparedFence.generation != fence.generation
        {
            return nil
        }
        let hold = session.beginDraftAttachmentIntake()
        let (stream, release) = AsyncStream<Void>.makeStream()
        Task {
            for await _ in stream {}
            hold.cancel()
        }
        return .init(fence: fence, release: release)
    }

    enum W25AttachmentIntakePreparation {
        case missing, blocked, ready(W25AttachmentIntakeFence)
    }

    func w25PrepareAttachmentIntake(tabID: UUID) -> W25AttachmentIntakePreparation {
        guard let session = scope.sessions[tabID] else { return .missing }
        return w25AllowsAttachmentIntake(session) ? .ready(w25AttachmentFence(session)) : .blocked
    }

    func w25AllowsAttachmentIntake(_ session: AgentTabSession) -> Bool {
        !session.bindingTransitionInProgress && session.activeComposerSubmitAttempt == nil
    }

    func w25AllowsAttachmentIntake(tabID: UUID) async -> W25AttachmentIntakePreparation {
        w25PrepareAttachmentIntake(tabID: tabID)
    }

    func w25AcceptsAttachments(tabID: UUID, fence: W25AttachmentIntakeFence, composeTabExists: Bool) async -> Bool {
        w25AcceptsAttachments(tabID: tabID, fence: fence, composeTabExists: composeTabExists, requiresImages: true)
    }

    private func w25AcceptsAttachments(
        tabID: UUID, fence: W25AttachmentIntakeFence, composeTabExists: Bool, requiresImages: Bool
    ) -> Bool {
        if let session = scope.sessions[tabID], ObjectIdentifier(session) == fence.identity {
            if requiresImages, !w25AllowsAttachmentIntake(session) { return false }
            if scope.drafts.isLeaving(session) { return composeTabExists }
            return session.persistentSessionBindingIdentity == fence.binding && session.bindingTransitionGeneration == fence.generation
        }
        // Once deletion detaches the original chat, the surviving compose tab owns the draft.
        guard let sessionID = fence.binding?.sessionID else { return false }
        return composeTabExists && scope.store.deletionStatus(sessionID) != .live
    }

    func w25ImageAttachmentBlockReason(tabID: UUID, fallbackAgent: AgentProviderKind) async -> AgentImageAttachmentBlockReason? {
        Self.w25ImageAttachmentBlockReason(tabID: tabID, agent: scope.sessions[tabID]?.selectedAgent ?? fallbackAgent)
    }

    /// Keep the intake hold on the session actor across the queued import, without handing the session to the importer.
    func w25BeginAttachmentIntake(
        tabID: UUID, hold: W25AttachmentIntakeHold, requiresImages: Bool,
        previousIntake: Task<Void, Never>?, store: AgentAttachmentStore, workspaceDirectory: URL, failures: [AgentAttachmentFailure],
        admission: @Sendable () async -> (allowed: Bool, composeTabExists: Bool, fallbackAgent: AgentProviderKind),
        importFiles: @Sendable ([AgentFileAttachment]) async -> AgentAttachmentIntakeOutcome,
        refreshNotice: @Sendable (UUID) async -> Void
    ) async -> Bool {
        let fence = hold.fence
        defer { hold.release.finish() }
        await previousIntake?.value
        let before = await admission()
        guard before.allowed, w25AcceptsAttachments(tabID: tabID, fence: fence, composeTabExists: before.composeTabExists, requiresImages: requiresImages),
              !requiresImages || Self.w25ImageAttachmentBlockReason(tabID: tabID, agent: scope.sessions[tabID]?.selectedAgent ?? before.fallbackAgent) == nil
        else { return false }
        let pending = (scope.sessions[tabID]?.pendingFileAttachments ?? []) + (scope.drafts.pendingTabDrafts[tabID]?.attachments ?? [])
        let outcome = await importFiles(pending)
        let after = await admission()
        return await w25CommitAttachmentIntake(
            tabID: tabID, fence: fence, allowed: after.allowed, composeTabExists: after.composeTabExists,
            requiresImages: requiresImages, fallbackAgent: after.fallbackAgent, outcome: outcome, failures: failures,
            store: store, workspaceDirectory: workspaceDirectory, refreshNotice: refreshNotice
        )
    }

    private func w25CommitAttachmentIntake(
        tabID: UUID, fence: W25AttachmentIntakeFence, allowed: Bool, composeTabExists: Bool,
        requiresImages: Bool, fallbackAgent: AgentProviderKind, outcome: AgentAttachmentIntakeOutcome, failures: [AgentAttachmentFailure],
        store: AgentAttachmentStore, workspaceDirectory: URL, refreshNotice: @Sendable (UUID) async -> Void
    ) async -> Bool {
        // No suspension between the final authority check and publication.
        guard allowed, w25AcceptsAttachments(tabID: tabID, fence: fence, composeTabExists: composeTabExists, requiresImages: requiresImages),
              !requiresImages || Self.w25ImageAttachmentBlockReason(tabID: tabID, agent: scope.sessions[tabID]?.selectedAgent ?? fallbackAgent) == nil
        else {
            store.clearConsumedLocalFiles(outcome.imported, workspaceDirectory: workspaceDirectory)
            return false
        }
        let messages = (failures + outcome.failures).map(Self.w25AttachmentFailureMessage)
        let showsNotice = scope.sessions[tabID].map { w25PublishAttachmentFailures(messages, to: $0) } ?? false
        if !outcome.imported.isEmpty {
            scope.drafts.attach(outcome.imported, tabID: tabID)
            if let session = scope.sessions[tabID] {
                w25_refreshSnapshotCache(for: session)
            }
        }
        if showsNotice { await refreshNotice(tabID) }
        return messages.isEmpty
    }

    nonisolated static func w25AttachmentFailureMessage(_ failure: AgentAttachmentFailure) -> String {
        "Failed to attach \(failure.fileName): \(failure.reason)"
    }

    func w25PublishAttachmentFailures(
        _ messages: [String], session: @autoclosure () -> AgentTabSession?, refreshNotice: @Sendable () -> Void
    ) {
        guard !messages.isEmpty, let session = session() else { return }
        if w25PublishAttachmentFailures(messages, to: session) { refreshNotice() }
    }

    func w25PublishAttachmentBlockReason(tabID: UUID, fence: W25AttachmentIntakeFence, reason: AgentImageAttachmentBlockReason) async -> Bool {
        guard let session = scope.sessions[tabID], ObjectIdentifier(session) == fence.identity,
              session.persistentSessionBindingIdentity == fence.binding,
              session.bindingTransitionGeneration == fence.generation else { return false }
        return w25PublishAttachmentFailures([reason.message], to: session)
    }

    private func w25PublishAttachmentFailures(_ messages: [String], to session: AgentTabSession) -> Bool {
        guard !messages.isEmpty else { return false }
        if AgentSessionAttachmentRuntime.presentAttachmentFailures(messages, to: session) {
            w25_refreshSnapshotCache(for: session)
            return true
        }
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session)
        w25_refreshSnapshotCache(for: session)
        return false
    }

    func w25AcknowledgeAttachmentNotice(_ notice: AgentImageAttachmentNoticeProps, session: AgentTabSession, refreshNotice: @Sendable () -> Void) {
        guard scope.sessions[notice.tabID] === session,
              AgentSessionAttachmentRuntime.acknowledgeAttachmentNotice(notice.id, for: session) else { return }
        w25_refreshSnapshotCache(for: session)
        refreshNotice()
    }

    func w25RemovePendingFileAttachment(tabID: UUID, attachmentID: UUID, session: AgentTabSession) {
        w25UpdateAttachments(tabID: tabID, session: session) {
            AgentSessionAttachmentRuntime.removePendingFileAttachments(for: session, where: { $0.id == attachmentID })
        }
    }

    func w25ClearPendingFileAttachments(tabID: UUID, session: AgentTabSession) {
        w25UpdateAttachments(tabID: tabID, session: session) {
            AgentSessionAttachmentRuntime.removePendingFileAttachments(for: session, where: { _ in true })
        }
    }

    func w25AddPendingTaggedFile(relativePath: String, displayName: String?, session: @autoclosure () -> AgentTabSession) {
        let trimmedPath = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return }
        let normalizedPath = AgentSessionProviderInputRuntime.unescapeTaggedPath(trimmedPath)
        let name = (displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? normalizedPath
        scope.drafts.addPendingTaggedFile(.init(relativePath: normalizedPath, displayName: name), to: session())
    }

    func w25RemovePendingTaggedFile(tabID: UUID, attachmentID: UUID, session: AgentTabSession) {
        w25UpdateAttachments(tabID: tabID, session: session) {
            AgentSessionAttachmentRuntime.removePendingTaggedFiles(for: session, where: { $0.id == attachmentID })
        }
    }

    func w25SyncPendingTaggedFilesFromDraft(tabID: UUID, text: String, session: AgentTabSession) {
        w25UpdateAttachments(tabID: tabID, session: session) {
            AgentSessionAttachmentRuntime.syncPendingTaggedFiles(for: session, withDraft: text)
        }
    }

    private func w25UpdateAttachments(tabID: UUID, session: AgentTabSession, change: () -> Bool) {
        guard change() else { return }
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: tabID)
    }

    func w25AttachmentLocation(
        session: AgentTabSession, workspaceDirectory: URL?, retainedRootOverride: (@Sendable () -> URL?)?,
        workspaceLocation: @Sendable (UUID?) async -> (retainedRoot: URL?, sessionLocation: WorkspaceSessionLocation?)
    ) async -> AgentSessionAttachmentLocation? {
        guard let workspaceDirectory else { return nil }
        if let retainedRootOverride {
            return .init(workspaceDirectory: workspaceDirectory, retainedRoot: retainedRootOverride()?.standardizedFileURL)
        }
        let location = await workspaceLocation(session.persistentSessionBindingIdentity?.workspaceID)
        return .init(workspaceDirectory: workspaceDirectory, retainedRoot: location.retainedRoot, sessionLocation: location.sessionLocation)
    }

    func w25AttachmentSweepProtection() async -> (sessionIDs: Set<UUID>, temporaryPaths: Set<String>) {
        scope.store.attachmentSweepProtection()
    }

    func w25OracleAuthorizedAttachmentPaths(
        tabID: UUID, agentSessionID: UUID?, location: AgentSessionAttachmentLocation?
    ) -> [String] {
        guard let agentSessionID, let session = scope.sessions[tabID], session.activeAgentSessionID == agentSessionID,
              let location else { return [] }
        return Self.w25OracleAuthorizedAttachmentPaths(session: session, agentSessionID: agentSessionID, location: location)
    }

    func w25OracleAuthorizedAttachmentPathsCommand(
        tabID: UUID, agentSessionID: UUID?, workspaceDirectory: URL?, retainedRoot: URL?
    ) async -> [String] {
        w25OracleAuthorizedAttachmentPaths(
            tabID: tabID, agentSessionID: agentSessionID,
            location: workspaceDirectory.map { .init(workspaceDirectory: $0, retainedRoot: retainedRoot) }
        )
    }

    static func w25OracleAuthorizedAttachmentPaths(session: AgentTabSession, agentSessionID: UUID, location: AgentSessionAttachmentLocation) -> [String] {
        let storagePrefix = AgentAttachmentStore.managedStorageRootURL(for: location.workspaceDirectory).path + "/"
        let retainedStore = location.retainedRoot.map { AgentSessionAttachmentStore(rootURL: $0) }

        var candidates: [AgentFileAttachment] = []
        switch session.attachmentTurnState {
        case .idle:
            break
        case let .reserved(_, attachments), let .consumed(_, attachments):
            candidates.append(contentsOf: attachments)
        }
        candidates.append(contentsOf: session.attachmentsPendingProviderConsumptionCleanup)
        for item in session.items where item.kind == .user {
            candidates.append(contentsOf: item.attachments)
        }

        var seen: Set<String> = []
        var paths: [String] = []
        for attachment in candidates {
            guard case let .localFile(path) = attachment.source else { continue }
            let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
            let isManagedTemporaryFile = standardized.hasPrefix(storagePrefix)
                && !standardized.dropFirst(storagePrefix.count).contains("/")
            let isRetainedSessionFile = retainedStore?.isRetainedPath(standardized, sessionID: agentSessionID) == true
            guard isManagedTemporaryFile || isRetainedSessionFile,
                  seen.insert(standardized).inserted
            else { continue }
            paths.append(standardized)
        }
        return paths
    }

    func w25HasCurrentRunCatalogRouteToken(_ token: AgentSessionLinkRunCatalogRouteToken, tabID: UUID) -> Bool {
        scope.mcp.hasCurrentRunCatalogRouteToken(token, tabID: tabID)
    }

    // MARK: - Presented composer submission

    func w25CaptureSubmittedDraft(_ claim: AgentSessionComposerSubmitClaim) {
        claim.scope.submissions.captureSubmittedDraft(claim)
    }

    func w25ComposerAttemptID(_ claim: AgentSessionComposerSubmitClaim) -> UUID {
        claim.attempt.id
    }

    func w25ComposerSourceTabID(_ session: AgentTabSession) -> UUID {
        session.tabID
    }

    func w25ComposerSourceTabIDCommand(_ session: AgentTabSession) async -> UUID {
        session.tabID
    }

    func w25WithdrawPresentedComposerSubmission(id: UUID, sourceTabID: UUID, explicitCancellation: Bool) -> Bool {
        guard let session = scope.sessions[sourceTabID],
              let attempt = session.activeComposerSubmitAttempt, attempt.id == id,
              let claim = scope.submissions.cleanupClaim(attempt: attempt, session: session) else { return false }
        // Once a canonical writer is bound, navigation releases presentation only.
        if !explicitCancellation, claim.canonicalHost != nil,
           claim.attempt.target.route == .existingAgentSession || claim.sourceSession.isUnsentForegroundComposer
        {
            return false
        }
        // The receipt restores the editor without releasing the producer's finalization hold.
        if explicitCancellation {
            return claim.cancellation.withdraw(on: session) || claim.cancellation.cancelPresentedInput(on: session)
        }
        return claim.cancellation.withdrawForPresentationDeparture(on: session)
    }

    func w25WithdrawPresentedComposerSubmissionCommand(id: UUID, sourceTabID: UUID, explicitCancellation: Bool) async -> Bool {
        w25WithdrawPresentedComposerSubmission(id: id, sourceTabID: sourceTabID, explicitCancellation: explicitCancellation)
    }

    func w25FinishPresentedComposerSubmitAttempt(_ claim: AgentSessionComposerSubmitClaim, result: W25TurnSubmissionResult) async -> UUID {
        if case let .blocked(message) = result {
            claim.cancellation.restoreOwedDraftIfNeeded(message: message)
        } else {
            claim.scope.submissions.endCopyWithoutRow(claim)
        }
        return claim.attempt.id
    }

    func w25ResolvedNativeSlashCommand(
        in text: String,
        session: AgentTabSession,
        destination: AgentProviderKind? = nil
    ) -> W25ResolvedSlashCommand? {
        guard let (command, token) = AgentSessionProviderInputRuntime.nativeCodexCommand(
            in: text, provider: destination ?? session.selectedAgent
        ) else { return nil }
        let argumentsText = (text as NSString)
            .substring(with: token.argumentsRange)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return W25ResolvedSlashCommand(command: command, token: token, argumentsText: argumentsText)
    }

    func w25PrepareNativeSlashPreparedUserTurn(
        _ invocation: W25ResolvedSlashCommand
    ) -> W25PreparedSlashTurn {
        switch invocation.command {
        case .computerUse:
            W25PreparedSlashTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: invocation.argumentsText),
                bubbleWorkflow: CodexComputerUseWorkflow.bubbleWorkflowDefinition(),
                shouldEnableCodexComputerUse: true
            )
        case .compact, .goal:
            W25PreparedSlashTurn(
                command: invocation.command,
                argumentsText: invocation.argumentsText,
                providerText: invocation.argumentsText,
                bubbleWorkflow: nil,
                shouldEnableCodexComputerUse: false
            )
        }
    }

    func w25ValidateNativeSlashCommandUsage(
        _ invocation: W25ResolvedSlashCommand,
        session: AgentTabSession,
        attachments: [AgentFileAttachment],
        taggedFiles: [AgentTaggedFileAttachment],
        activeWorkflow: AgentWorkflowDefinition?,
        deferComputerUseRuntimeCheckUntilArming: Bool = false
    ) -> W25TurnSubmissionResult? {
        let argumentsText = invocation.argumentsText
        if activeWorkflow != nil,
           invocation.command.behavior == .userTurnWrapper
        {
            return .blocked(message: "/\(invocation.command.rawValue) is a Codex native workflow that starts its own provider turn. Clear the selected prompt workflow before using it.")
        }
        if !attachments.isEmpty || !taggedFiles.isEmpty {
            let suffix = invocation.command == .computerUse ? " yet" : ""
            return .blocked(message: "The /\(invocation.command.rawValue) command cannot be used with attachments or tagged files\(suffix).")
        }
        switch invocation.command {
        case .compact:
            if !argumentsText.isEmpty {
                return .blocked(message: "/compact does not take arguments.")
            }
        case .goal:
            if case let .setObjective(objective) = CodexGoalSlashPolicy.goalSlashAction(from: argumentsText) {
                if let message = CodexGoalSlashPolicy.goalObjectiveValidationMessage(objective) {
                    return .blocked(message: message)
                }
                if let activeWorkflow {
                    if case let .unavailable(reason) = w25EffectiveWorkflowAvailability(activeWorkflow, session: session) {
                        return .blocked(message: reason.message)
                    }
                    let includeBuiltInCleanupGuidance = GlobalSettingsStore.sharedSessionSettings().showBuiltInWorkflowCleanupGuidance
                    switch CodexGoalSlashPolicy.composeGoalObjective(
                        rawObjective: objective,
                        selectedWorkflow: activeWorkflow,
                        housekeeping: effectiveWorkflowRouteToolSupport.workflowHousekeeping(enabled: includeBuiltInCleanupGuidance)
                    ) {
                    case .success:
                        break
                    case let .failure(message):
                        return .blocked(message: message)
                    }
                }
            }
        case .computerUse:
            break
        }
        let shouldCheckAvailability = invocation.command == .computerUse
            || session.activeAgentSessionID == nil
            || session.hasLoadedPersistedState
        if shouldCheckAvailability,
           let availabilityMessage = codexCoordinator.nativeSlashCommandAvailabilityMessage(
               invocation.command,
               argumentsText: argumentsText,
               session: session,
               deferComputerUseRuntimeCheckUntilArming: deferComputerUseRuntimeCheckUntilArming
           )
        {
            return .blocked(message: availabilityMessage)
        }
        return nil
    }

    var w25RequiredLinks: AgentSessionLinkExecutionRuntime {
        guard let links = scope.linkExecution else {
            preconditionFailure("Link execution must be installed by host composition before presentation.")
        }
        return links
    }

    // MARK: - Composer queue

    enum W25QueueResult: Equatable {
        case queued
        case notEligible
        case refused(message: String)
    }

    /// Presentation admission for composer callers. Queue state and
    /// reservation completion remain owned here, including after prepared input suspends.
    struct W25QueueAdmission {
        let input: @AgentSessionActor () -> AgentSessionProviderInputRuntime
        let disabledReason: @AgentSessionActor (UUID, AgentTabSession) -> String?
        let publishWorkflow: @Sendable (UUID, AgentWorkflowDefinition?) -> Void
        let makeTarget: @AgentSessionActor (UUID, AgentTabSession) -> AgentComposerSubmitTarget?
        let claim: @AgentSessionActor (AgentComposerSubmitAttempt) -> AgentSessionComposerSubmitClaimResult
        let prepared: W25PreparedTurnBridge
        let staleMessage: String
    }

    func w25SlashSkillUsageFailure(
        in text: String, activeWorkflow: AgentWorkflowDefinition?, agentKind: AgentProviderKind, input: AgentSessionProviderInputRuntime
    ) -> String? {
        let invocations = input.resolvedSlashSkillInvocations(in: text, agentKind: agentKind)
        guard !invocations.isEmpty else { return nil }
        if invocations.count > 1 { return "Only one /skill can be used per message." }
        if activeWorkflow != nil { return "Use either a selected workflow or a /skill, not both." }
        return nil
    }

    func w25ComposeOrdinaryUserTurnText(
        _ text: String,
        computerUseArmed: Bool,
        includesInterview: Bool,
        workflow: AgentWorkflowDefinition?,
        includeBuiltInCleanupGuidance: Bool
    ) -> String {
        var effectiveUserText = text
        if computerUseArmed {
            effectiveUserText = CodexComputerUseWorkflow.renderProviderPrompt(userInstructions: effectiveUserText)
        }
        if includesInterview {
            effectiveUserText = """
            <interview_first>
            Before starting this task, interview me to make sure you fully understand what I need. Follow these rules exactly:
            \("")
            1. Ask ONE question at a time using the `ask_user` tool. Always include an `options` array with 2–4 concrete multiple-choice answers so I can respond quickly. Add a final option like "Other (I'll explain)" when my answer might not be listed.
            2. After each answer, adapt your next question based on what I told you. Narrow in on specifics — don't repeat what you already know.
            3. Ask 1–3 questions total. Stop early if the task is already clear enough.
            4. After the interview, briefly summarize what you learned and how it shapes your approach, then proceed with the task.
            \("")
            Example flow:
            - Q1: "What's the main goal?" → options: ["Add new feature", "Fix a bug", "Refactor existing code", "Other (I'll explain)"]
            - User picks "Add new feature"
            - Q2 (adapted): "Where should this feature live?" → options: ["Extend FooView", "New standalone view", "Backend service layer", "Other (I'll explain)"]
            - ...and so on, each question building on previous answers.
            </interview_first>
            \("")
            \(effectiveUserText)
            """
        }

        return workflow?.wrapUserText(
            effectiveUserText,
            housekeeping: effectiveWorkflowRouteToolSupport.workflowHousekeeping(enabled: includeBuiltInCleanupGuidance)
        ) ?? effectiveUserText
    }

    private func w25CanEditQueue(_ session: AgentTabSession) -> Bool {
        guard !scope.isRetiring, !scope.hasReleasedWriterClaims else { return false }
        // A handover keeps its marker until the new provider accepts the first prompt. Input can wait behind it, and a
        // message that waited for the switch starts that prompt.
        return !session.isComposerSubmissionInFlight && !session.terminalCommitInProgress
            && !session.mcpFollowUpRunPending && !session.isPreparingInitialWorktree
            && !session.isChangingExecutionLocation && !session.bindingTransitionInProgress
            && !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
            && session.operationAdmissionFailureMessage == nil
            && (session.pendingHandoff.providerSwitchDelivery != .ready || !session.runState.isActive)
    }

    /// No turn will take this input. The provider switch that waits or runs here starts it.
    private func w25SwitchTakesInput(for session: AgentTabSession) -> Bool {
        guard !scope.isRetiring, !scope.hasReleasedWriterClaims else { return false }
        if scope.handoff.switchHoldsComposer(of: session) { return true }
        guard let waiting = session.pendingProviderPick, !session.runState.isActive else { return false }
        // A pick that was taken back still starts the messages it held, so a new one goes behind them.
        return waiting.pick != nil || session.pendingInstructions.contains { $0.queuedTurn != nil }
    }

    func w25CanQueueComposerMessage(for session: AgentTabSession) -> Bool {
        if w25SwitchTakesInput(for: session) { return true }
        guard w25CanEditQueue(session), session.runState.isActive else { return false }
        if session.runState == .waitingForUser {
            guard scope.linkExecution?.inputRouting(
                for: session, hasImages: !session.pendingFileAttachments.isEmpty
            ).composer == .followUp else { return false }
        }
        if session.selectedAgent == .codexExec {
            return !session.isCodexComputerUseArmed && session.codexControllerFeatureState?.computerUseEnabled != true
                && !codexCoordinator.isCodexCompactionInFlight(session: session)
        }
        return session.selectedAgent.usesClaudeNativeRuntime || session.selectedAgent.acpProviderID != nil
    }

    /// Return goes straight to the agent unless it cannot be delivered now or would overtake a waiting message.
    func w25ReturnMustWait(for session: AgentTabSession) -> Bool {
        if w25SwitchTakesInput(for: session) { return true }
        guard session.runState.isActive, let links = scope.linkExecution else { return false }
        let route = links.inputRouting(for: session, hasImages: !session.pendingFileAttachments.isEmpty).composer
        // The message is meant for the picked provider. Only an answer still goes to this one.
        if session.pendingProviderPick?.pick != nil { return route != .waitingInstruction }
        switch route {
        case .followUp: return true
        case .steer, .codex:
            return session.acpSteerSlotIsTaken || session.pendingHandoff.providerSwitchDelivery == .sending
                || session.pendingInstructions.contains { $0.queuedTurn?.delivery == .steerWhenReady }
        case .start, .waitingInstruction, .restartClaudeForImages: return false
        }
    }

    func w25CanPromoteQueuedComposerMessage(_ turn: AgentQueuedComposerTurn, for session: AgentTabSession) -> Bool {
        guard w25CanEditQueue(session), session.pendingHandoff.providerSwitchDelivery == nil || !session.runState.isActive,
              !scope.continuation.hasPendingStarts(for: session),
              let links = scope.linkExecution else { return false }
        switch links.inputRouting(for: session, hasImages: !turn.attachments.isEmpty).composer {
        case .start, .waitingInstruction: return true
        case .steer: return !session.acpSteerSlotIsTaken
        case .codex: return !session.runState.isActive || (session.runState == .running && w25CanQueueComposerMessage(for: session))
        case .restartClaudeForImages, .followUp: return false
        }
    }

    private func w25PublishQueueChange(_ session: AgentTabSession) {
        scope.drafts.markComposerQueueChanged(session)
        scope.presentation.bindingChanged(session)
        scope.persistence.scheduleSave(for: session.tabID)
        scope.presentation.requestUIRefresh(for: session, urgent: true)
    }

    /// Takes the composer's input in one step: checks the chat, empties its draft and hands the input to `take`, with
    /// nothing in between. If `take` returns a reason, the text goes back once, with that reason.
    private func w25TakeComposerInput(
        _ text: String, for target: AgentComposerSubmitTarget, acknowledgingThrough sequence: UInt64, take: () -> String?
    ) {
        let tabID = target.tabID, chatID = target.expectedSourceAgentSessionID
        defer {
            w25ClearOptimisticDraft(ifMatching: .init(text: "", restorationSequence: sequence), for: tabID)
            if let session = scope.sessions[tabID] {
                w25_refreshSnapshotCache(for: session)
            }
        }
        var refusal: String? = AgentModeViewModel.staleComposerSubmitTargetMessage
        if let session = scope.sessions[tabID], ObjectIdentifier(session) == target.expectedSourceTabSessionIdentity,
           session.activeAgentSessionID == chatID, !session.bindingTransitionInProgress,
           session.persistentSessionBindingIdentity == target.expectedPersistentBindingIdentity,
           (scope.drafts.ledger.tabs[tabID]?.replacementSequence ?? 0) <= sequence
        {
            scope.drafts.store(tabID: tabID, text: text, acknowledgingThrough: sequence)
            refusal = take()
            scope.drafts.store(tabID: tabID, text: "", acknowledgingThrough: sequence)
        } else if scope.drafts.text(for: tabID) == text {
            // What was typed until the key press is still here. It would come back twice, or move to the tab's next chat.
            scope.drafts.store(tabID: tabID, text: "", acknowledgingThrough: sequence)
        }
        if let refusal {
            w25ReturnComposerText(text, tabID: tabID, chatID: chatID, message: refusal)
        }
    }

    func w25QueueComposerInput(
        _ text: String, for target: AgentComposerSubmitTarget, acknowledgingThrough sequence: UInt64,
        delivery: AgentQueuedComposerTurn.Delivery, admission: W25QueueAdmission
    ) -> W25QueueResult {
        var result = W25QueueResult.refused(message: admission.staleMessage)
        w25TakeComposerInput(text, for: target, acknowledgingThrough: sequence) {
            result = w25EnqueueComposerMessage(
                tabID: target.tabID, rawDraftSnapshot: text, delivery: delivery, admission: admission
            )
            switch result {
            case .queued: return nil
            case let .refused(message): return message
            case .notEligible:
                let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return isEmpty ? nil : "The message couldn’t be queued. Check the draft before sending again."
            }
        }
        return result
    }

    enum W25ComposerSend {
        case queued
        case sending(Task<W25TurnSubmissionResult, Never>, W25SubmitClaimAcceptedSnapshot?)
        /// The text is back already, with its reason.
        case refused(AgentSessionComposerSubmitClaimRejection?)
    }

    /// A Return that waits has a `queueAdmission` and goes to the queue first. If nothing has to wait anymore, it is sent.
    func w25SendComposerInput(
        _ attempt: AgentComposerSubmitAttempt, acknowledgingThrough sequence: UInt64,
        queueAdmission: W25QueueAdmission?, presentationRejection: String?,
        foregroundDraftCarrierProvider: @Sendable (UUID, UUID) -> ComposeTabState?,
        execute: @escaping @Sendable (AgentSessionComposerSubmitClaim) async -> W25TurnSubmissionResult
    ) -> W25ComposerSend {
        var outcome = W25ComposerSend.refused(nil)
        w25TakeComposerInput(attempt.rawDraftSnapshot, for: attempt.target, acknowledgingThrough: sequence) {
            if scope.sessions[attempt.sourceTabID]?.hasDraftIntake == true {
                return "Wait for the attachment to finish importing before sending this message."
            }
            if let queueAdmission {
                switch w25EnqueueComposerMessage(
                    tabID: attempt.sourceTabID, rawDraftSnapshot: attempt.rawDraftSnapshot, delivery: .steerWhenReady,
                    admission: queueAdmission
                ) {
                case .queued:
                    outcome = .queued
                    return nil
                case let .refused(message): return message
                case .notEligible: break
                }
            }
            let (result, acceptedLog) = w25_claimComposerSubmitAttempt(
                attempt, presentationRejection: presentationRejection,
                foregroundDraftCarrierProvider: foregroundDraftCarrierProvider,
                awaitsExecutor: true, allowsPendingStartWithdrawal: true
            )
            switch result {
            case let .claimed(claim):
                claim.scope.submissions.captureSubmittedDraft(claim)
                outcome = .sending(
                    claim.scope.retainMessageEffect(for: claim.sourceSession) { await execute(claim) }, acceptedLog
                )
                return nil
            case let .rejected(rejection):
                outcome = .refused(rejection)
                return AgentModeViewModel.staleComposerSubmitTargetMessage
            }
        }
        return outcome
    }

    /// Puts the text above whatever the composer has now. While the tab switches chats or has another one, the text
    /// waits for its own chat and the composer only gets the reason. A closing chat saves it instead, with the
    /// composer's files if they belong to this text.
    func w25ReturnComposerText(_ text: String, tabID: UUID, chatID: UUID?, message: String, ownsFiles: Bool = true) {
        if let session = scope.sessions[tabID] {
            if let chatID, let currentID = session.activeAgentSessionID,
               currentID != chatID || session.bindingTransitionInProgress
            {
                scope.drafts.keep(text, forChat: chatID)
                guard !message.isEmpty else { return }
                scope.drafts.restore(
                    tabID: tabID, text: "", message: "Your message wasn’t sent. It’s back in the chat you typed it in.",
                    strategy: .prependAlways, isReturned: false
                )
                return
            }
            let draft = AgentQueuedDraft(
                text: text, attachments: ownsFiles ? session.pendingFileAttachments : [],
                tags: ownsFiles ? session.pendingTaggedFileAttachments : [],
                workflow: ownsFiles ? session.selectedWorkflow : nil, queuedID: UUID()
            )
            guard !scope.drafts.park(draft, for: session) else { return }
        }
        scope.drafts.restore(tabID: tabID, text: text, message: message, strategy: .prependAlways)
    }

    /// Enqueues the composer's current input onto the session's existing turn-boundary queue
    /// without materializing a `.user` transcript row until dispatch.
    @discardableResult
    func w25EnqueueComposerMessage(
        tabID: UUID,
        rawDraftSnapshot: String? = nil,
        delivery: AgentQueuedComposerTurn.Delivery, admission: W25QueueAdmission
    ) -> W25QueueResult {
        guard let session = scope.sessions[tabID] else { return .notEligible }
        let files = session.pendingFileAttachments
        let taggedFiles = session.pendingTaggedFileAttachments
        let isReturn = delivery == .steerWhenReady
        if isReturn, !w25ReturnMustWait(for: session) { return .notEligible }
        // The ordinary send path can still take text. It refuses files that cannot be steered.
        let keepsDraft = isReturn && (!files.isEmpty || !taggedFiles.isEmpty)
        if session.selectedAgent == .codexExec,
           session.runState.isActive,
           session.codexControllerFeatureState?.computerUseEnabled == true
        {
            return .refused(message: "Computer Use sessions cannot queue follow-up turns.")
        }
        if session.hasDraftIntake {
            return .refused(message: "Wait for the attachment to finish importing before queueing this message.")
        }
        // A Stop that outlived its deadline would hold the message for good.
        if w25SwitchTakesInput(for: session), session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
           !AgentSessionRunStartRuntime.retireTimedOutManagedStop(for: session)
        {
            return .refused(message: "Stopping this run…")
        }
        guard w25CanQueueComposerMessage(for: session) else {
            return keepsDraft ? .refused(message: "Cannot queue this message right now. Your draft is unchanged.") : .notEligible
        }
        if let reason = admission.disabledReason(tabID, session) {
            return .refused(message: reason)
        }

        let rawDraft = rawDraftSnapshot ?? scope.drafts.text(for: tabID)
        let acceptedVersion = scope.drafts.composerTextVersion(for: tabID)
        let trimmedText = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || !files.isEmpty || !taggedFiles.isEmpty || session.selectedWorkflow != nil else {
            return .notEligible
        }
        let awaitsProvider = session.pendingProviderPick?.pick != nil || w25SwitchTakesInput(for: session)
        let destination = awaitsProvider ? scope.handoff.shownPick(for: session)?.agent ?? session.selectedAgent : session.selectedAgent
        // A new provider has nothing to compact, so `/compact` would become its first message.
        let isEarlyCompact = awaitsProvider && trimmedText == "/compact" && files.isEmpty && taggedFiles.isEmpty
        if let command = AgentSessionProviderInputRuntime.nativeCodexCommand(in: trimmedText, provider: destination)?.command.rawValue
            ?? (isEarlyCompact ? "compact" : nil)
        {
            if isReturn, !keepsDraft, !awaitsProvider { return .notEligible }
            return .refused(message: "Run /\(command) after the \(awaitsProvider ? "switch" : "current turn finishes").")
        }
        let activeWorkflow = session.selectedWorkflow
        if let activeWorkflow, case let .unavailable(reason) = AgentWorkflowAvailability.current(
            activeWorkflow, routeToolSupport: effectiveWorkflowRouteToolSupport, sessionPolicy: session.workflowSessionPolicy
        ) {
            return .refused(message: reason.message)
        }
        if let message = w25SlashSkillUsageFailure(
            in: trimmedText, activeWorkflow: activeWorkflow, agentKind: destination, input: admission.input()
        ) {
            return .refused(message: message)
        }

        let composedBaseText = w25ComposeOrdinaryUserTurnText(
            trimmedText,
            computerUseArmed: false,
            includesInterview: false,
            workflow: activeWorkflow,
            includeBuiltInCleanupGuidance: GlobalSettingsStore.sharedSessionSettings().showBuiltInWorkflowCleanupGuidance
        )
        let workflowGeneration = session.userWorkflowSelectionMutationGeneration

        let turn = AgentQueuedComposerTurn(
            displayText: trimmedText, attachments: files, tags: taggedFiles, workflow: activeWorkflow,
            workflowGeneration: workflowGeneration, delivery: awaitsProvider ? .afterTurn : delivery
        )
        let instruction = AgentRunPendingInstruction(
            providerText: composedBaseText, localDraftText: rawDraft, stopFence: AgentRunStartStopFence(session: session),
            skipsSlashExpansion: activeWorkflow != nil, queuedTurn: turn
        )
        let clearedWorkflow = scope.drafts.enqueueComposerInstruction(instruction, for: session, acceptedVersion: acceptedVersion)
        if clearedWorkflow { admission.publishWorkflow(tabID, session.selectedWorkflow) }
        w25PublishQueueChange(session)
        let persistence = scope.persistence
        if let workspaceID = persistence.composition?.workspaceID {
            // The chat's file is where this message belongs, so it must not wait for a pause.
            Task { _ = await persistence.flushSaveRequired(for: tabID, workspaceID: workspaceID) }
        }
        if isReturn {
            // The user just asked to steer, so this may interrupt.
            w25SendReadyMessages(in: session, mayInterrupt: true, admission: admission)
            if session.pendingInstructions.contains(where: { $0.queuedTurn?.id == turn.id }) {
                scope.submissions.releaseInputWaits(for: session, message: nil, host: self)
            }
        }
        return .queued
    }

    /// Sends the oldest waiting message if this moment is safe, then continues once it is accepted.
    /// Never loop here: a refused promotion can leave its message in the queue.
    func w25SendReadyMessages(in session: AgentTabSession, mayInterrupt: Bool, admission: W25QueueAdmission) {
        guard scope.sessions[session.tabID] === session, session.runState.isActive,
              mayInterrupt || session.runState == .waitingForUser || session.steersWithoutInterrupting,
              let turn = session.pendingInstructions.lazy.compactMap(\.queuedTurn).first(where: { $0.delivery == .steerWhenReady }),
              w25CanPromoteQueuedComposerMessage(turn, for: session) else { return }
        _ = w25PromoteQueuedComposerMessageToSteer(tabID: session.tabID, id: turn.id, mayInterrupt: mayInterrupt, admission: admission) { [weak self] in
            self?.w25SendReadyMessages(in: session, mayInterrupt: mayInterrupt, admission: admission)
        }
    }

    func w25SendReadyMessages(tabID: UUID, mayInterrupt: Bool, admission: W25QueueAdmission) {
        guard let session = scope.sessions[tabID] else { return }
        w25SendReadyMessages(in: session, mayInterrupt: mayInterrupt, admission: admission)
    }

    /// Cancels an unreserved queued composer message and restores its draft, tagged files,
    /// and generation-matched workflow back into the composer.
    @discardableResult
    func w25CancelQueuedComposerMessage(tabID: UUID, id: UUID, publishWorkflow: @Sendable (UUID, AgentWorkflowDefinition?) -> Void) -> Bool {
        guard let session = scope.sessions[tabID], w25CanEditQueue(session) || w25SwitchTakesInput(for: session),
              scope.drafts.cancelQueuedComposerInstruction(id, for: session) else { return false }
        publishWorkflow(tabID, session.selectedWorkflow)
        w25PublishQueueChange(session)
        return true
    }

    /// Starts the first message that waited for a provider switch. The rest follow it as after any other turn. No turn end
    /// is left to start them, so if the first one is refused, all of them return to the composer.
    func w25StartQueuedMessages(in session: AgentTabSession, admission: W25QueueAdmission?) {
        guard scope.sessions[session.tabID] === session, !scope.isRetiring, !session.runState.isActive,
              let turn = session.pendingInstructions.lazy.compactMap(\.queuedTurn).first else { return }
        // Queued before the pick, `/compact` was meant for the old conversation.
        let isEarlyCompact = turn.displayText == "/compact" && turn.attachments.isEmpty && turn.tags.isEmpty
            && session.pendingHandoff.providerSwitchDelivery != nil
        guard !isEarlyCompact, let admission = admission ?? w25CanonicalQueueAdmission() else {
            return w25ReturnQueuedMessages(in: session)
        }
        let result = w25PromoteQueuedComposerMessageToSteer(
            tabID: session.tabID, id: turn.id, mayInterrupt: true, admission: admission,
            onRefused: { [weak self] in self?.w25ReturnQueuedMessages(in: session) }
        )
        if case .blocked = result { w25ReturnQueuedMessages(in: session) }
    }

    /// Each one goes above the text already there, so the last goes back first. A closing chat keeps its queue by itself.
    func w25ReturnQueuedMessages(in session: AgentTabSession) {
        let ownBinding = session.persistentSessionBindingIdentity
        let isOwn: (AgentRunPendingInstruction) -> Bool = {
            $0.stopFence?.binding == ownBinding && ($0.queuedTurn != nil || $0.peerOrigin != nil)
        }
        let own = session.pendingInstructions.filter(isOwn)
        guard !scope.isRetiring, !own.isEmpty else { return }
        for id in own.compactMap(\.queuedTurn?.id).reversed() {
            _ = scope.drafts.cancelQueuedComposerInstruction(id, for: session)
        }
        // The rest go back to the window that sent them. Any other message in the queue may be another agent's, so it stays.
        let texts = scope.drafts.takeLocalDrafts(
            AgentSessionDraftRuntime.restoreLocalFollowUpInputs(session, where: isOwn), for: session
        )
        session.pendingInstructions.removeAll(where: isOwn)
        if !texts.isEmpty {
            let text = texts.joined(separator: "\n")
            scope.drafts.restore(tabID: session.tabID, text: text, message: "Returned queued message to the composer", strategy: .prependAlways)
        }
        w25PublishQueueChange(session)
    }

    /// Send the captured input through the same steering route as Return, without consuming a newer draft.
    func w25PromoteQueuedComposerMessageToSteer(
        tabID: UUID, id: UUID, mayInterrupt: Bool, admission: W25QueueAdmission,
        onRefused: (@AgentSessionActor () -> Void)? = nil, onAccepted: (@AgentSessionActor () -> Void)? = nil
    ) -> W25TurnSubmissionResult {
        guard let session = scope.sessions[tabID],
              let instruction = session.pendingInstructions.first(where: { $0.queuedTurn?.id == id }),
              let turn = instruction.queuedTurn, let raw = instruction.localDraftText,
              w25CanPromoteQueuedComposerMessage(turn, for: session),
              let target = admission.makeTarget(tabID, session),
              instruction.stopFence?.permitsStart(of: session) == true
        else { return .blocked(message: admission.staleMessage) }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: raw
        )
        guard case let .claimed(claim) = admission.claim(attempt) else {
            return .blocked(message: "Another submission is already in progress.")
        }
        guard session.beginQueuedComposerDispatch(instruction) else {
            _ = claim.scope.submissions.release(claim)
            return .blocked(message: admission.staleMessage)
        }
        scope.presentation.bindingChanged(session)
        claim.cancellation.oweDraftRestoration(turn.restorationText(for: session, draft: raw))

        func bindingIsCurrent() -> Bool {
            scope.sessions[tabID] === session && instruction.stopFence?.binding == session.persistentSessionBindingIdentity
        }
        var returnedToQueue = false
        /// Reading tagged files suspends. The opening an automatic send started from may have closed.
        func mayStillSend() -> Bool {
            guard !mayInterrupt, let links = scope.linkExecution else { return true }
            switch links.inputRouting(for: session, hasImages: !turn.attachments.isEmpty).composer {
            case .codex, .start, .waitingInstruction: return true
            case .steer: if session.steersWithoutInterrupting { return true }
            case .followUp, .restartClaudeForImages: break
            }
            // A run that is ending has already taken its next message, so this one returns to the composer.
            guard session.runState.isActive, !session.terminalCommitInProgress else { return false }
            _ = claim.cancellation.takeOwedDraftForRecovery()
            session.requeueComposerDispatch(instruction, id: id)
            returnedToQueue = true
            return false
        }
        func finish(_ result: W25TurnSubmissionResult) {
            // Releasing the claim schedules the next check, so hold the messages behind a refusal first.
            session.finishQueuedComposerDispatch(id) {
                if case .blocked = result { return !returnedToQueue && bindingIsCurrent() }
                return false
            }
            if returnedToQueue {
                _ = claim.scope.submissions.release(claim)
                if bindingIsCurrent() { w25PublishQueueChange(session) }
                return
            }
            _ = claim.scope.submissions.release(claim)
            guard bindingIsCurrent() else { return }
            if case .blocked = result, !scope.drafts.recoverRetiringTurn(instruction, for: session) {
                onRefused?()
                scope.drafts.restoreRejectedSubmission(
                    session: session,
                    draftText: claim.cancellation.didRestoreDraft ? "" : turn.restorationText(for: session, draft: raw),
                    attachments: turn.attachments, taggedFiles: turn.tags,
                    workflow: turn.workflow, workflowMutationGeneration: turn.workflowGeneration, message: "Queued message could not be sent"
                )
                admission.publishWorkflow(tabID, session.selectedWorkflow)
            }
            w25PublishQueueChange(session)
            if result == .submitted { onAccepted?() }
        }

        var scheduled = false
        let result = w25SubmitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: turn.displayText, attachmentsToSend: turn.attachments,
            taggedFilesToSend: turn.tags, activeWorkflow: turn.workflow, rawDraftText: raw, composerOrigin: .localComposer,
            restorationSelectedWorkflow: turn.workflow, restorationSelectedWorkflowMutationGeneration: turn.workflowGeneration,
            stopFence: instruction.stopFence, remoteInterviewFirst: false, providerSwitchClaim: claim, consumesComposerState: false, rowID: id,
            mayStillSend: mayStillSend, onRefused: onRefused,
            scheduledProviderSwitchSubmission: { task in
                scheduled = true
                Task { await finish(task.value) }
            },
            bridge: admission.prepared
        )
        if !scheduled { finish(result) }
        return result
    }

    /// ID-only commands operate on a restored canonical writer, not a presenter carrier.
    /// They do not materialize tabs or borrow the window's interview/file selection state.
    enum W25QueueDelivery {
        case afterTurn, steerWhenReady

        fileprivate var delivery: AgentQueuedComposerTurn.Delivery {
            switch self {
            case .afterTurn: .afterTurn
            case .steerWhenReady: .steerWhenReady
            }
        }
    }

    private func w25CanonicalPresenterIsCurrent() -> Bool {
        workspaceActivation?.isCurrent == true
    }

    private func w25CanonicalWorkspaceID() -> UUID? {
        workspaceActivation?.key.owner.workspaceID
    }

    private func w25CanonicalQueueAdmission() -> W25QueueAdmission? {
        guard let activation = workspaceActivation, activation.isCurrent, !route.isClosing, !scope.isRetiring,
              let input = scope.installedProviderInput, let links = scope.linkExecution else { return nil }
        let stale = AgentSessionComposerSubmitRuntime.staleTargetMessage
        let makeTarget: (UUID, AgentTabSession) -> AgentComposerSubmitTarget? = { links.makeComposerSubmitTarget(tabID: $0, session: $1) }
        let claim: (AgentComposerSubmitAttempt) -> AgentSessionComposerSubmitClaimResult = { [self] in scope.submissions.claim($0) }
        let prepared = W25PreparedTurnBridge(
            includeCleanupGuidance: GlobalSettingsStore.sharedSessionSettings().showBuiltInWorkflowCleanupGuidance,
            staleMessage: stale,
            workspaceID: { activation.key.owner.workspaceID },
            presenterIsCurrent: { [weak self] in await self?.w25CanonicalPresenterIsCurrent() == true },
            liveWorkspaceID: { [weak self] in await self?.w25CanonicalWorkspaceID() }, publishWorkflowAsync: { _, _ in },
            interviewFirst: { false }, clearInterviewFirst: {}, publishWorkflow: { _, _ in },
            autoSelect: { _, _, _ in }, makeTarget: makeTarget, claim: claim,
            recordResult: { _, _ in }, providerInput: { input }, workspacePaths: { [] }, workspaceSource: { _, _ in nil },
            hasMCPServer: { false }, wakeControlledWaiters: { _, _, _ in }, legacyEndpoint: { _, _ in nil },
            start: { _, _, _, _, _, _, _, _, _ in .preDispatchRejected(message: AgentSessionComposerSubmitRuntime.staleTargetMessage) },
            cancelForRestart: { _ in }, beforeAdmission: nil, afterTaggedPreparation: nil, afterAttachmentRestartStop: nil,
            attachmentRestartFinished: nil, initializeLegacyRunService: {}, codexLog: { _ in }, steeringLog: { _ in }
        )
        return .init(
            input: { input }, disabledReason: { _, session in session.operationAdmissionFailureMessage },
            publishWorkflow: { _, _ in }, makeTarget: makeTarget, claim: claim, prepared: prepared, staleMessage: stale
        )
    }

    func w25EnqueueComposerMessageCommand(
        tabID: UUID, rawDraftSnapshot: String? = nil, delivery: W25QueueDelivery = .afterTurn
    ) async -> W25QueueResult {
        guard let admission = w25CanonicalQueueAdmission(), let session = scope.sessions[tabID],
              admission.makeTarget(tabID, session) != nil else { return .notEligible }
        return w25EnqueueComposerMessage(
            tabID: tabID, rawDraftSnapshot: rawDraftSnapshot, delivery: delivery.delivery, admission: admission
        )
    }

    func w25PromoteQueuedComposerMessageToSteerCommand(tabID: UUID, id: UUID, mayInterrupt: Bool = true) async -> W25TurnSubmissionResult {
        guard let admission = w25CanonicalQueueAdmission() else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        return w25PromoteQueuedComposerMessageToSteer(tabID: tabID, id: id, mayInterrupt: mayInterrupt, admission: admission)
    }

    func w25SendReadyMessagesCommand(tabID: UUID, mayInterrupt: Bool) async {
        guard let admission = w25CanonicalQueueAdmission(), let session = scope.sessions[tabID] else { return }
        w25SendReadyMessages(in: session, mayInterrupt: mayInterrupt, admission: admission)
    }

    func w25SubmitUserTurnCommand(
        tabID: UUID, text: String, rawDraftText: String? = nil, remoteAttachments: [AgentFileAttachment]? = nil,
        codexFenceMessage: String? = nil
    ) async -> W25TurnSubmissionResult {
        guard let admission = w25CanonicalQueueAdmission(), let session = scope.sessions[tabID],
              let availability = workspaceActivation?.modelAvailability,
              let target = admission.makeTarget(tabID, session)
        else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rawDraftText ?? text
        )
        guard case let .claimed(claim) = admission.claim(attempt) else { return .blocked(message: admission.staleMessage) }
        defer { _ = claim.scope.submissions.release(claim) }
        // This command admits a restored writer. It cannot create, hydrate or arm a window's composer.
        let bridge = W25UserTurnBridge(
            prepared: admission.prepared, availability: availability, materialize: { _ in session },
            unavailableMessage: { "\($0.displayName) is unavailable." },
            retireTimedOutStop: { _ in false }, refreshSkills: {}, codexFenceMessage: { codexFenceMessage },
            hydrate: { _, _ in }, isMarkedActive: { _ in false }, setMarkedActive: { _, _ in },
            publishRunStart: { _, _ in }, clearMarkedActive: { _ in }, initializeRunService: {}
        )
        var pending: Task<W25TurnSubmissionResult, Never>?
        let result = await w25SubmitUserTurn(
            text: text, tabID: tabID, rawDraftText: rawDraftText, providerSwitchClaim: claim,
            remoteAttachments: remoteAttachments, scheduledProviderSwitchSubmission: { pending = $0 },
            stopFence: .init(session: session), bridge: bridge
        )
        guard let pending else { return result }
        return await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
    }

    func w25SubmitPreparedUserTurnCommand(
        tabID: UUID, text: String, attachments: [AgentFileAttachment] = [], taggedFiles: [AgentTaggedFileAttachment] = [],
        workflow: AgentWorkflowDefinition? = nil, rawDraftText: String? = nil
    ) async -> W25TurnSubmissionResult {
        guard let admission = w25CanonicalQueueAdmission(), let session = scope.sessions[tabID],
              let target = admission.makeTarget(tabID, session)
        else {
            return .blocked(message: AgentSessionComposerSubmitRuntime.staleTargetMessage)
        }
        let attempt = AgentComposerSubmitAttempt(
            id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: rawDraftText ?? text
        )
        guard case let .claimed(claim) = admission.claim(attempt) else { return .blocked(message: admission.staleMessage) }
        defer { _ = claim.scope.submissions.release(claim) }
        var pending: Task<W25TurnSubmissionResult, Never>?
        let result = w25SubmitPreparedUserTurn(
            tabID: tabID, session: session, trimmedText: text, attachmentsToSend: attachments, taggedFilesToSend: taggedFiles,
            activeWorkflow: workflow, rawDraftText: rawDraftText, stopFence: .init(session: session),
            providerSwitchClaim: claim, consumesComposerState: false,
            scheduledProviderSwitchSubmission: { pending = $0 }, bridge: admission.prepared
        )
        guard let pending else { return result }
        return await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
    }

    func w25CancelQueuedComposerMessageCommand(tabID: UUID, id: UUID) async -> Bool {
        w25CancelQueuedComposerMessage(tabID: tabID, id: id, publishWorkflow: { _, _ in })
    }
}

typealias W25MCPDeliveryTiming = AgentModeViewModel.MCPActiveInstructionDeliverySignalTiming
typealias W25ActiveSteeringRoute = AgentModeViewModel.ActiveProviderSteeringRoute
typealias W25ResolvedSlashCommand = AgentModeViewModel.ResolvedNativeSlashCommand
typealias W25PreparedSlashTurn = AgentModeViewModel.NativeSlashPreparedUserTurn
typealias W25PendingTurnState = AgentModeViewModel.PendingUserTurnState
typealias W25TurnSubmissionResult = AgentModeViewModel.UserTurnSubmissionResult

extension AgentTabSession {
    func userQueuedComposerMessages(canPromote: (AgentQueuedComposerTurn) -> Bool) -> [AgentQueuedComposerMessageProps] {
        // Transfer can briefly expose both owners. Only the original editable queue has actions.
        var seen: Set<UUID> = []
        var sending: [AgentQueuedComposerMessageProps] = []
        func show(_ draft: AgentQueuedDraft) {
            guard let id = draft.queuedID, seen.insert(id).inserted else { return }
            sending.append(.init(
                id: id, displayText: draft.text, attachmentCount: draft.attachments.count, taggedFileCount: draft.tags.count,
                workflowName: draft.workflowName, isReserved: true, canPromoteNow: false, sendsWhenReady: false, isSending: true
            ))
        }
        func showLocal(_ input: any AgentSteeringInput) {
            guard input.peerOrigin == nil, input.optimisticUserItemID != nil,
                  !input.draftText.isEmpty || !input.attachments.isEmpty || !input.taggedFileAttachments.isEmpty else { return }
            show(input.returnedInput.draft)
        }
        for entry in composerState.dispatching where entry.stopFence?.binding == persistentSessionBindingIdentity {
            if let draft = AgentQueuedDraft(entry) {
                show(draft)
            }
        }
        if selectedAgent == .codexExec {
            func fallback(_ entry: CodexFallbackQueueEntry) {
                guard entry.origin == .manual, entry.stopFence?.binding == persistentSessionBindingIdentity else { return }
                showLocal(entry)
            }
            if let head = codexFallbackDispatchInFlight, head.state == .dispatching {
                fallback(head)
            }
            for entry in codexFallbackQueue {
                fallback(entry)
            }
        } else if selectedAgent.usesClaudeNativeRuntime {
            for entry in pendingClaudeSteeringInstructions where entry.targetRunAttemptID == activeRunAttemptID {
                showLocal(entry)
            }
        } else {
            for entry in (acpSteeringAttemptLedger?.inFlight?.entries ?? []) + pendingACPSteeringInstructions
                where entry.managed == nil && entry.targetRunAttemptID == activeRunAttemptID
            {
                showLocal(entry)
            }
        }
        return sending + pendingInstructions.compactMap { instruction in
            guard let turn = instruction.queuedTurn, !seen.contains(turn.id) else { return nil }
            return AgentQueuedComposerMessageProps(
                id: turn.id, displayText: turn.displayText, attachmentCount: turn.attachments.count, taggedFileCount: turn.tags.count,
                workflowName: turn.workflow?.displayName, isReserved: terminalCommitInProgress || mcpFollowUpRunPending,
                canPromoteNow: canPromote(turn), sendsWhenReady: turn.delivery == .steerWhenReady && steersWithoutInterrupting
            )
        }
    }
}
