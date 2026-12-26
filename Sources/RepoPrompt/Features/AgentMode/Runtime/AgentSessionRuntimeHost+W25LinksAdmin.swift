import Combine
import Foundation
import MCP
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

/// Per-host attention observer storage held inside `Runtime/` so `AgentModeViewModel` never
/// subscribes directly to `AgentTabSession` publishers.
private final class W25AttentionObserverBox {
    var observers: [UUID: AnyCancellable] = [:]
    var observedSessionIdentities: [UUID: ObjectIdentifier] = [:]
}

private enum W25AttentionObserverRegistry {
    /// Accessed exclusively on `AgentSessionRuntimeHost`'s actor isolation; weak keys automatically
    /// release observers when a host deallocates.
    private nonisolated(unsafe) static let boxes = NSMapTable<AgentSessionRuntimeHost, W25AttentionObserverBox>.weakToStrongObjects()

    static func box(for host: AgentSessionRuntimeHost) -> W25AttentionObserverBox {
        if let existing = boxes.object(forKey: host) {
            return existing
        }
        let created = W25AttentionObserverBox()
        boxes.setObject(created, forKey: host)
        return created
    }

    static func pruneIfEmpty(for host: AgentSessionRuntimeHost) {
        if let box = boxes.object(forKey: host), box.observers.isEmpty {
            boxes.removeObject(forKey: host)
        }
    }
}

/// Wave 2.5 runtime boundary for SessionLinks, MCPResident, Lanes, Carrier, SessionAdmin,
/// RemoteControl, NotificationActions, AttentionNotifications, and Delegation.
///
/// Inherits `AgentSessionRuntimeHost`'s actor isolation (flips to `@AgentSessionActor` in W4
/// alongside `AgentSessionRuntimeHost`). All `async` entry points accept only `Sendable` parameters
/// (never `AgentTabSession`) and return `Sendable` value snapshots.
extension AgentSessionRuntimeHost {
    private var w25LinkExecution: AgentSessionLinkExecutionRuntime {
        guard let runtime = scope.linkExecution else {
            preconditionFailure("Link execution must be installed by host composition before presentation.")
        }
        return runtime
    }

    // MARK: - Sendable Snapshots

    struct W25ForkSourceSnapshot: Equatable, Sendable {
        let tabID: UUID
        let workspaceID: UUID
        let cutoff: UUID
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
        let persistedReasoningEffortRaw: String?
    }

    struct W25RemoteSessionSnapshot: Equatable, Sendable {
        let tabID: UUID
        let activeAgentSessionID: UUID?
        let selectedAgent: AgentProviderKind
        let selectedModelRaw: String
        let selectedReasoningEffortRaw: String?
        let selectedClaudeEffortRaw: String?
        let isRunActive: Bool
        let hasBlockingInteraction: Bool
        let hasProviderSwitchDelivery: Bool
        let allowedAgents: [AgentProviderKind]
    }

    struct W25CarrierWorkspaceProjection: Equatable, Sendable {
        let activeWorkspaceMatches: Bool
        let hasMatchingCarrier: Bool
        let isStashed: Bool
        let workspaceValidForHandoff: Bool
        let carrierCount: Int
        let carrierActiveAgentSessionID: UUID?
    }

    struct W25OwnedSubagentDeletionBinding: Equatable, Sendable {
        let tabID: UUID
        let sessionID: UUID
        let bindingGeneration: UUID
        let bindingTransitionGeneration: UInt64
    }

    struct W25DeleteSessionPreparation: Equatable, Sendable {
        let hadLiveSession: Bool
        let hasDraftIntake: Bool
    }

    struct W25OversightPolicySnapshot: Equatable, Sendable {
        let tabID: UUID
        let sessionID: UUID
        let autoWakeOnUpdates: Bool
        let autoWakeTargetSessionIDs: Set<UUID>
        let routineWakeIntervalEnabled: Bool
        let routineWakeIntervalSeconds: Int
        let periodicIdleWakeEnabled: Bool
        let periodicIdleWakeIntervalSeconds: Int
    }

    struct W25ModelConfigurationSnapshot: Equatable, Sendable {
        let tabID: UUID
        let selectedModelRaw: String
        let selectedReasoningEffortRaw: String?
        let displayName: String
    }

    // MARK: - Attention Notifications

    func w25SyncAttentionNotificationObservers(onChange: @escaping @Sendable () -> Void) async {
        let box = W25AttentionObserverRegistry.box(for: self)
        for (tabID, identity) in box.observedSessionIdentities
            where scope.sessions[tabID].map({ ObjectIdentifier($0) }) != identity
        {
            box.observers.removeValue(forKey: tabID)?.cancel()
            box.observedSessionIdentities.removeValue(forKey: tabID)
        }
        for (tabID, session) in scope.sessions where box.observers[tabID] == nil {
            box.observers[tabID] = Self.w25AttentionChangePublisher(for: session).sink { _ in onChange() }
            box.observedSessionIdentities[tabID] = ObjectIdentifier(session)
        }
        W25AttentionObserverRegistry.pruneIfEmpty(for: self)
    }

    func w25AttentionSessionSnapshots(includeInteraction: Bool) async -> [AgentAttentionSessionSnapshot] {
        scope.sessions.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { tabID in
            scope.sessions[tabID].map { Self.w25AttentionSessionSnapshot(for: $0, includeInteraction: includeInteraction) }
        }
    }

    func w25AttentionSessionSnapshot(tabID: UUID, includeInteraction: Bool) async -> AgentAttentionSessionSnapshot? {
        scope.sessions[tabID].map { Self.w25AttentionSessionSnapshot(for: $0, includeInteraction: includeInteraction) }
    }

    static func w25AttentionSessionSnapshot(for session: AgentTabSession, includeInteraction: Bool) -> AgentAttentionSessionSnapshot {
        AgentAttentionSessionSnapshot(
            tabID: session.tabID,
            activeAgentSessionID: session.activeAgentSessionID,
            interaction: includeInteraction ? AgentPendingInteractionDescriptor.make(from: session) : nil,
            turnMarker: includeInteraction ? nil : AgentNotificationTurnMarker.make(from: session)
        )
    }

    private static func w25AttentionChangePublisher(for session: AgentTabSession) -> AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            session.runStateDidChangeSignal.map { _ in () }.eraseToAnyPublisher(),
            session.interactionStateDidChangeSignal.eraseToAnyPublisher(),
            session.hookGateStateDidChangeSignal.eraseToAnyPublisher()
        ]).eraseToAnyPublisher()
    }

    // MARK: - Delegation Lifecycle & Placement

    func w25InstallForkDestination(
        isActiveWorkspace: @escaping @Sendable (UUID) async -> Bool,
        prepareOnMain: @escaping @Sendable (W25ForkSourceSnapshot, @escaping AgentTabSession.Predicate) async throws -> AgentSessionRuntimeStore.WriterIdentity
    ) async {
        scope.administration.prepareForkDestination = { [weak scope] request in
            guard let scope, scope.sessions[request.source.tabID] === request.source, request.isStillAuthorized() else {
                throw SessionAdminHostError.sessionUnavailable
            }
            let workspaceMatches = await isActiveWorkspace(request.workspaceID)
            guard workspaceMatches, scope.sessions[request.source.tabID] === request.source, request.isStillAuthorized() else {
                throw SessionAdminHostError.sessionUnavailable
            }
            let source = request.source
            let snapshot = W25ForkSourceSnapshot(
                tabID: source.tabID, workspaceID: request.workspaceID, cutoff: request.cutoff,
                selectedAgent: source.selectedAgent, selectedModelRaw: source.selectedModelRaw,
                persistedReasoningEffortRaw: source.persistedReasoningEffortRaw
            )
            let identity = try await prepareOnMain(snapshot) { request.isStillAuthorized() }
            return .init(identity: identity)
        }
    }

    func w25CommitDelegationPlacement(
        sessionID: UUID, organizationalParentID: UUID?, delegationScopeID: UUID?,
        projectWriter: (AgentSessionRuntimeStore.Writer) -> Void
    ) async throws -> DelegationPlacementCommit? {
        try w25CommitDelegationPlacementSync(
            sessionID: sessionID, organizationalParentID: organizationalParentID,
            delegationScopeID: delegationScopeID, projectWriter: projectWriter
        )
    }

    func w25CommitDelegationPlacementSync(
        sessionID: UUID, organizationalParentID: UUID?, delegationScopeID: UUID?,
        projectWriter: (AgentSessionRuntimeStore.Writer) -> Void
    ) throws -> DelegationPlacementCommit? {
        guard let command = try w25RuntimeCommandSync(sessionID: sessionID) else { return nil }
        return try command.commitDelegationPlacement(
            organizationalParentID: organizationalParentID, delegationScopeID: delegationScopeID, project: projectWriter
        )
    }

    func w25DelegationSpawnTargetPlacement(
        liveTabID: UUID?, expectedSessionID: UUID, indexFallback: DelegationSpawnTargetPlacement?
    ) async -> DelegationSpawnTargetPlacement? {
        w25DelegationSpawnTargetPlacementSync(liveTabID: liveTabID, expectedSessionID: expectedSessionID, indexFallback: indexFallback)
    }

    func w25DelegationSpawnTargetPlacementSync(
        liveTabID: UUID?, expectedSessionID: UUID, indexFallback: DelegationSpawnTargetPlacement?
    ) -> DelegationSpawnTargetPlacement? {
        let live: AgentTabSession? = liveTabID.flatMap { tabID in
            guard let session = scope.sessions[tabID], session.activeAgentSessionID == expectedSessionID else { return nil }
            return session
        }
        guard live != nil || indexFallback != nil else { return nil }
        return DelegationSpawnTargetPlacement(
            organizationalParentID: live?.organizationalParentID ?? indexFallback?.organizationalParentID,
            parentSessionID: live?.parentSessionID ?? indexFallback?.parentSessionID,
            createdByOverseerSessionID: live?.createdByOverseerSessionID ?? indexFallback?.createdByOverseerSessionID,
            delegationScopeID: live?.delegationScopeID ?? indexFallback?.delegationScopeID
        )
    }

    func w25StageCreationDelegationPlacementIfUnplacedSync(
        creationHandle: AgentSessionCreationHandle, sessionID: UUID, creatorSessionID: UUID, delegationScopeID: UUID,
        isCurrentCreation: Bool
    ) throws -> Bool {
        let session = creationHandle.session
        try w25RequireSessionConfigurationAdmissionSync(
            session,
            creationHandle: creationHandle,
            requireCurrentCreation: { try w25RequireCurrentCreationPreparationSync($0, isCurrentCreation: isCurrentCreation) },
            admitCommand: { try w25RuntimeCommandSync(sessionID: $0, requirement: $1) }
        )
        guard session.activeAgentSessionID == sessionID else {
            throw DelegationPlacementPersistenceError.ownerChanged
        }
        return DelegationSpawnAdmission.applyCreationStamp(
            to: session, creatorSessionID: creatorSessionID, delegationScopeID: delegationScopeID
        )
    }

    // MARK: - Notification Actions

    func w25NotificationSessionSync(tabID: UUID) -> AgentTabSession? {
        scope.sessions[tabID]
    }

    func w25NotificationSessionIsMCPControlledSync(tabID: UUID) -> Bool {
        scope.sessions[tabID]?.mcpControlContext != nil
    }

    func w25NotificationSubmitApprovalSync(
        tabID: UUID, requestID: UUID, decision: AgentApprovalDecision, approvalStore: ApplyEditsApprovalStore
    ) -> Bool {
        guard let session = scope.sessions[tabID], let sessionID = session.activeAgentSessionID,
              let command = try? w25RuntimeCommandSync(sessionID: sessionID), command.writer.session === session
        else { return false }
        return scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .submitApprovalDecision(command: command, requestID: requestID, decision: decision)
    }

    func w25NotificationDeclinePermissionsSync(tabID: UUID, requestID: UUID, approvalStore: ApplyEditsApprovalStore) -> Bool {
        guard let session = scope.sessions[tabID], let request = session.pendingPermissionsRequest,
              request.id == requestID, let sessionID = session.activeAgentSessionID,
              let command = try? w25RuntimeCommandSync(sessionID: sessionID), command.writer.session === session
        else { return false }
        return scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .submitPermissionsDecision(command: command, requestID: request.id, decision: .decline)
    }

    func w25NotificationSubmitAskUserSync(
        tabID: UUID, interactionID: UUID, draftsByQuestionID: [String: AgentAskUserDraft], approvalStore: ApplyEditsApprovalStore
    ) throws -> Bool {
        guard let session = scope.sessions[tabID], session.pendingAskUser?.interaction.id == interactionID,
              let sessionID = session.activeAgentSessionID,
              let command = try w25RuntimeCommandSync(sessionID: sessionID), command.writer.session === session
        else { return false }
        return try scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .submitAskUserResponse(command: command, interactionID: interactionID, draftsByQuestionID: draftsByQuestionID)
    }

    func w25NotificationSkipAskUserSync(tabID: UUID, interactionID: UUID, approvalStore: ApplyEditsApprovalStore) -> Bool {
        guard let session = scope.sessions[tabID], session.pendingAskUser?.interaction.id == interactionID,
              let sessionID = session.activeAgentSessionID,
              let command = try? w25RuntimeCommandSync(sessionID: sessionID), command.writer.session === session
        else { return false }
        return scope.interactions(routeID: routeID, approvalStore: approvalStore)
            .skipAskUser(command: command, interactionID: interactionID)
    }

    func w25NotificationSubmitUserInputSync(
        tabID: UUID, requestID: UUID, answers: [String: [String]], approvalStore: ApplyEditsApprovalStore
    ) -> Bool {
        guard let session = scope.sessions[tabID], let request = session.pendingUserInputRequest,
              request.id == requestID, let sessionID = session.activeAgentSessionID,
              let command = try? w25RuntimeCommandSync(sessionID: sessionID), command.writer.session === session
        else { return false }
        return scope.interactions(routeID: routeID, approvalStore: approvalStore).submitUserInputResponse(
            command: command, requestID: request.id, response: AgentRequestUserInputResponse(answersByQuestionID: answers)
        )
    }

    // MARK: - Remote Control

    func w25RemoteCodexToolBinding() async -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        w25RemoteCodexToolBindingSync()
    }

    func w25RemoteCodexToolBindingSync() -> (binding: AgentProviderControlsBinding, isMutable: Bool) {
        let binding = providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
        let hasActiveCodexRun = scope.sessions.values.contains { $0.selectedAgent == .codexExec && $0.runState.isActive }
        return (binding, !hasActiveCodexRun)
    }

    func w25TopLevelCodexControlsBindingSync() -> AgentProviderControlsBinding {
        providerBindingService.topLevelSettingsControlsBinding(providerID: .codex)
    }

    func w25RemoteSessionSnapshot(
        tabID: UUID, expectedSessionID: UUID?, availableAgents: [AgentProviderKind]
    ) async -> W25RemoteSessionSnapshot? {
        w25RemoteSessionSnapshotSync(tabID: tabID, expectedSessionID: expectedSessionID, availableAgents: availableAgents)
    }

    func w25RemoteSessionSnapshotSync(
        tabID: UUID, expectedSessionID: UUID?, availableAgents: [AgentProviderKind]
    ) -> W25RemoteSessionSnapshot? {
        guard let session = scope.sessions[tabID] else { return nil }
        if let expectedSessionID, session.activeAgentSessionID != expectedSessionID {
            return nil
        }
        return W25RemoteSessionSnapshot(
            tabID: session.tabID, activeAgentSessionID: session.activeAgentSessionID,
            selectedAgent: session.selectedAgent, selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw,
            selectedClaudeEffortRaw: session.selectedClaudeEffortRaw,
            isRunActive: session.runState.isActive,
            hasBlockingInteraction: Self.w25HasBlockingInteraction(session),
            hasProviderSwitchDelivery: session.pendingHandoff.providerSwitchDelivery != nil,
            allowedAgents: availableAgents.filter { session.permitsMCPProviderSelection($0) }
        )
    }

    static func w25HasBlockingInteraction(_ session: AgentTabSession) -> Bool {
        session.pendingAskUser != nil || session.pendingUserInputRequest != nil
            || session.pendingMCPElicitationRequest != nil || session.pendingApproval != nil
            || session.pendingPermissionsRequest != nil || session.pendingCodexHookReview != nil
            || session.pendingWorktreeMergeReview != nil || session.pendingApplyEditsReview != nil
    }

    static func w25RemoteSelectableDiscoveryAgent(
        for agent: AgentProviderKind,
        availability: AgentModelCatalog.AvailabilityContext,
        codexCoordinator: CodexAgentModeCoordinator,
        codexDynamicModels: [CodexAppServerClient.RemoteModel]? = nil
    ) -> AgentModelCatalog.DiscoveryAgent? {
        guard AgentModelCatalog.isAgentAvailable(agent, availability: availability) else { return nil }
        let options = codexCoordinator.modelOptions(
            for: agent, availability: availability, codexDynamicModels: codexDynamicModels, includeClaudeEffortVariants: false
        )
        let visible = options.filter { !$0.isPlaceholderDefault }
        let selectable = visible.isEmpty ? options : visible
        guard !selectable.isEmpty else { return nil }
        return AgentModelCatalog.discoveryAgent(
            agent, availability: availability, modelOptions: selectable,
            preferredModelRaw: AgentModelCatalog.defaultModelRaw(
                for: agent, availability: availability, codexDynamicModels: codexDynamicModels
            )
        )
    }

    static func w25RemoteSessionSelectionCapabilities(
        for session: AgentTabSession,
        availability: AgentModelCatalog.AvailabilityContext,
        discoveryAgents: [AgentProviderKind: AgentModelCatalog.DiscoveryAgent]
    ) -> AgentSessionSelectionCapabilities? {
        let allowedAgents = AgentModelCatalog.selectableAgents(availability: availability).filter {
            discoveryAgents[$0] != nil && session.permitsMCPProviderSelection($0)
        }
        return AgentModeViewModel.buildRemoteSessionSelectionCapabilities(
            discoveryAgent: discoveryAgents[session.selectedAgent], allowedAgents: allowedAgents,
            modelRaw: session.selectedModelRaw,
            reasoningEffortRaw: session.selectedAgent.usesClaudeNativeRuntime
                ? session.selectedClaudeEffortRaw : session.selectedReasoningEffortRaw,
            isMutable: !session.runState.isActive && !w25HasBlockingInteraction(session)
                && session.pendingHandoff.providerSwitchDelivery == nil
        )
    }

    // MARK: - Carrier Publication

    static func w25CarrierMatchesSync(
        _ creation: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, handoff: Bool,
        workspaceProjection: (UUID, UUID, UUID) -> W25CarrierWorkspaceProjection
    ) -> Bool {
        let session = creation.session
        let projection = workspaceProjection(creation.workspaceID, session.tabID, creation.bindingToken.bindingIdentity.sessionID)
        return w25CarrierMatchesEvaluated(creation, in: scope, handoff: handoff, projection: projection)
    }

    private static func w25CarrierMatchesAsync(
        _ creation: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, handoff: Bool,
        workspaceProjection: @Sendable (UUID, UUID, UUID) async -> W25CarrierWorkspaceProjection
    ) async -> Bool {
        let session = creation.session
        let projection = await workspaceProjection(creation.workspaceID, session.tabID, creation.bindingToken.bindingIdentity.sessionID)
        return w25CarrierMatchesEvaluated(creation, in: scope, handoff: handoff, projection: projection)
    }

    private static func w25CarrierMatchesEvaluated(
        _ creation: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope, handoff: Bool,
        projection: W25CarrierWorkspaceProjection
    ) -> Bool {
        let session = creation.session
        let sessionID = creation.bindingToken.bindingIdentity.sessionID
        guard projection.activeWorkspaceMatches, scope.sessions[session.tabID] === session,
              session.currentRestorationBindingToken == creation.bindingToken, projection.hasMatchingCarrier
        else { return false }
        if let pending = session.unpublishedCarrier, pending.ownerID != creation.ownerID {
            return false
        }
        if handoff || session.unpublishedCarrier != nil {
            guard !projection.isStashed, projection.workspaceValidForHandoff, projection.carrierCount == 1 else {
                return false
            }
        }
        let unpublished = session.unpublishedCarrier?.installed == false
        guard projection.carrierActiveAgentSessionID == (unpublished ? nil : sessionID) else { return false }
        return session.creationHandleIsCurrent(creation)
            || session.qualifiedRestorationReadiness == .authoritative(creation.bindingToken, .freshBindingDurablyCreated)
    }

    static func w25PublishCarrier(
        _ handle: AgentSessionCreationHandle, in scope: AgentSessionRuntimeStore.Scope,
        workspaceProjection: @escaping @Sendable (UUID, UUID, UUID) async -> W25CarrierWorkspaceProjection,
        isCurrent: @escaping @Sendable () async -> Bool,
        compareAndSetCarrier: @escaping @Sendable (UUID, UUID, UUID) async -> Bool,
        saveWorkspace: @escaping @Sendable (UUID) async -> Bool
    ) async -> AgentSessionSaveCoreResult {
        let binding = handle.bindingToken.bindingIdentity
        let session = handle.session
        guard session.unpublishedCarrier?.ownerID == handle.ownerID, session.activeCreationSaveOwnerID == nil,
              await isCurrent(),
              await w25CarrierMatchesAsync(handle, in: scope, handoff: false, workspaceProjection: workspaceProjection),
              case let .unique(writer) = scope.resolveWriter(sessionID: binding.sessionID, expectedWorkspaceID: handle.workspaceID),
              writer.scope === scope, writer.session === session, writer.restoration == handle.bindingToken
        else { return .deferred("The destination changed before its saved transcript could be linked.") }

        session.activeCreationSaveOwnerID = handle.ownerID
        defer {
            if session.activeCreationSaveOwnerID == handle.ownerID {
                session.activeCreationSaveOwnerID = nil
            }
        }
        if session.unpublishedCarrier?.installed == false {
            guard await compareAndSetCarrier(binding.sessionID, binding.tabID, handle.workspaceID),
                  session.unpublishedCarrier?.ownerID == handle.ownerID
            else { return .deferred("The destination was rebound before publication.") }
            session.unpublishedCarrier?.installed = true
            scope.executableHost?.w25_refreshSnapshotCache(for: session)
        }
        let saved = await Task {
            guard await isCurrent(), writer.isCurrent,
                  await w25CarrierMatchesAsync(handle, in: scope, handoff: false, workspaceProjection: workspaceProjection)
            else { return false }
            return await saveWorkspace(handle.workspaceID)
        }.value
        guard saved, await isCurrent(), writer.isCurrent,
              await w25CarrierMatchesAsync(handle, in: scope, handoff: false, workspaceProjection: workspaceProjection),
              session.confirmCarrierPublication(handle)
        else { return .deferred("The conversation was saved but its workspace binding could not be confirmed.") }
        scope.executableHost?.w25_refreshSnapshotCache(for: session)
        return .durablySaved(handle.bindingToken)
    }

    // MARK: - Session Admin

    func w25HasWorkspaceActivation() async -> Bool {
        workspaceActivation != nil
    }

    func w25ClearChatSync(tabID: UUID, approvalStore: ApplyEditsApprovalStore) -> AgentTabSession? {
        scope.administration.clearChat(
            tabID: tabID, routeID: routeID, approvalStore: approvalStore,
            claudeCoordinator: claudeCoordinator, codexCoordinator: codexCoordinator
        )
    }

    func w25IsSessionBlockingProviderOperationsSync(tabID: UUID) -> Bool {
        scope.administration.isSessionBlockingProviderOperations(tabID: tabID)
    }

    static func w25SessionBlocksProviderOperationsSync(_ session: AgentTabSession?) -> Bool {
        session?.subscriptionAccountBinding.blocksProviderOperations == true
    }

    static func w25SessionActiveIDSync(_ session: AgentTabSession?) -> UUID? {
        session?.activeAgentSessionID
    }

    func w25SaveRenamedSessionSync(sessionID: UUID, tabID: UUID, name: String, source: String, workspaceID: UUID?) -> Bool {
        let session = scope.sessions[tabID]
        var shouldRenamePersistedOnDisk = false
        switch scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID) {
        case let .unique(writer):
            scope.administration.renameLiveSession(sessionID, writer: writer, to: name, localPersistence: scope.persistence)
        case .unavailable(.absent) where session == nil:
            shouldRenamePersistedOnDisk = true
        case .unavailable, .conflicting:
            if let session {
                scope.persistence.rename(session, to: name)
            }
        }
        scope.administration.finishLocalRenameEffects(tabID: tabID, name: name, source: source, codexCoordinator: codexCoordinator)
        return shouldRenamePersistedOnDisk
    }

    func w25IsWriterAbsentSync(sessionID: UUID) -> Bool {
        if case .unavailable(.absent) = scope.resolveWriter(sessionID: sessionID) {
            return true
        }
        return false
    }

    func w25RenameLiveSessionIfUnique(sessionID: UUID, expectedWorkspaceID: UUID?, to name: String) async {
        guard case let .unique(writer) = scope.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) else { return }
        scope.administration.renameLiveSession(sessionID, writer: writer, to: name, localPersistence: scope.persistence)
    }

    func w25IsSessionUntouchedForNewSessionSwallow(tabID: UUID, hasLinkedSession: Bool) async -> Bool {
        w25IsSessionUntouchedForNewSessionSwallowSync(tabID: tabID, hasLinkedSession: hasLinkedSession)
    }

    func w25IsSessionUntouchedForNewSessionSwallowSync(tabID: UUID, hasLinkedSession: Bool) -> Bool {
        scope.administration.isSessionUntouchedForNewSessionSwallow(tabID: tabID, hasLinkedSession: hasLinkedSession)
    }

    func w25UnboundLiveSessionSync(tabID: UUID) -> AgentTabSession? {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == nil else { return nil }
        return session
    }

    func w25FinishDeletedSessionDraft(tabID: UUID, session: AgentTabSession?) -> Bool {
        guard scope.sessions[tabID] === session else { return false }
        w25DrainPendingDraftOps()
        if scope.drafts.pendingTabDrafts[tabID] == nil {
            scope.drafts.ledger.remove(tabID: tabID)
        }
        return true
    }

    func w25SessionMatchesSync(tabID: UUID, session: AgentTabSession?) -> Bool {
        scope.sessions[tabID] === session
    }

    func w25CommitConfiguredCreation(_ handle: AgentSessionCreationHandle) async -> AgentSessionSaveCoreResult {
        w25_installLockBackedPersistenceSaverIfNeeded()
        let result = await scope.persistence.commitConfiguredCreation(handle)
        scope.noteDirectoryStateChanged(for: handle.session)
        w25_refreshSnapshotCache(for: handle.session)
        return result
    }

    func w25CleanupACPState(session: AgentTabSession) async {
        await session.teardownACPControllerIfPresent()
    }

    func w25CleanupProviderConversation(
        session: AgentTabSession, action: ProviderConversationCleanupAction, registry: ProviderConversationCleanupRegistry
    ) async -> ProviderConversationCleanupOutcome? {
        await scope.administration.cleanupProviderConversation(for: session, action: action, registry: registry)
    }

    func w25CleanUpDeletedSessionRuntime(
        session: AgentTabSession, action: ProviderConversationCleanupAction, registry: ProviderConversationCleanupRegistry,
        approvalStore: ApplyEditsApprovalStore,
        localOnlyWhileCurrent: AgentSessionAdministrationRuntime.LocalCleanupCurrencyCheck? = nil,
        cancelPersistedLoad: AgentTabSession.SessionCallback? = nil,
        teardownApplyEditsSync: AgentSessionMCPRuntime.SessionAsyncHandler,
        teardownMCPControl: W25TeardownMCPControlHandler
    ) async -> ProviderConversationCleanupOutcome? {
        await scope.administration.cleanUpDeletedSessionRuntime(
            session, action: action, registry: registry,
            interactionRuntime: scope.interactions(routeID: routeID, approvalStore: approvalStore),
            codexCoordinator: codexCoordinator, claudeCoordinator: claudeCoordinator,
            localOnlyWhileCurrent: localOnlyWhileCurrent,
            cancelPersistedLoad: cancelPersistedLoad ?? { session in
                session.persistedLoadTask?.cancel()
                session.persistedLoadTask = nil
            },
            teardownApplyEditsSync: teardownApplyEditsSync, teardownMCPControl: teardownMCPControl
        )
    }

    func w25PrepareOwnedSubagentDeletions(
        sessionIDs: Set<UUID>, workspaceID: UUID, expectedTabIDs: [UUID: UUID]
    ) async -> [W25OwnedSubagentDeletionBinding] {
        scope.sessions.values.compactMap { session -> W25OwnedSubagentDeletionBinding? in
            guard let id = session.activeAgentSessionID, sessionIDs.contains(id),
                  let persistent = session.persistentSessionBindingIdentity, persistent.workspaceID == workspaceID,
                  expectedTabIDs[id].map({ $0 == session.tabID }) ?? true
            else { return nil }
            let token = session.persistentBindingTransitionToken()
            return W25OwnedSubagentDeletionBinding(
                tabID: session.tabID, sessionID: id,
                bindingGeneration: persistent.generation, bindingTransitionGeneration: token.transitionGeneration
            )
        }
    }

    func w25CleanUpAndDetachOwnedSubagent(
        binding: W25OwnedSubagentDeletionBinding, action: ProviderConversationCleanupAction,
        registry: ProviderConversationCleanupRegistry, approvalStore: ApplyEditsApprovalStore,
        retirementOverride: AgentSessionMCPRuntime.SessionAsyncHandler?,
        cancelPersistedLoad: AgentTabSession.SessionCallback? = nil,
        teardownApplyEditsSync: AgentSessionMCPRuntime.SessionAsyncHandler,
        teardownMCPControl: W25TeardownMCPControlHandler
    ) async -> AgentSessionMCPRuntime.AsyncHook? {
        guard let session = scope.sessions[binding.tabID],
              session.activeAgentSessionID == binding.sessionID,
              session.persistentSessionBindingIdentity?.generation == binding.bindingGeneration,
              session.bindingTransitionGeneration == binding.bindingTransitionGeneration
        else { return nil }

        let transitionToken = session.persistentBindingTransitionToken()
        let isCurrent: AgentSessionAdministrationRuntime.LocalCleanupCurrencyCheck = { [weak self, weak session] in
            guard let self, let session else { return false }
            return scope.sessions[binding.tabID] === session
                && session.activeAgentSessionID == binding.sessionID && transitionToken.matches(session)
        }
        guard isCurrent() else { return nil }
        _ = await w25CleanUpDeletedSessionRuntime(
            session: session, action: action, registry: registry, approvalStore: approvalStore,
            localOnlyWhileCurrent: isCurrent, cancelPersistedLoad: cancelPersistedLoad,
            teardownApplyEditsSync: teardownApplyEditsSync, teardownMCPControl: teardownMCPControl
        )
        guard isCurrent() else { return nil }
        let retire = detachProviderResourcesForRetirement(session, retirementOverride: retirementOverride)
        guard isCurrent() else { return nil }
        return retire
    }

    func w25LiveTabIDs(forSessionID sessionID: UUID) async -> Set<UUID> {
        Set(scope.sessions.values.compactMap { $0.activeAgentSessionID == sessionID ? $0.tabID : nil })
    }

    func w25CleanUpDeletedSessionTabIfMatching(
        tabID: UUID, expectedSessionID: UUID, action: ProviderConversationCleanupAction,
        registry: ProviderConversationCleanupRegistry, approvalStore: ApplyEditsApprovalStore,
        cancelPersistedLoad: AgentTabSession.SessionCallback? = nil,
        teardownApplyEditsSync: AgentSessionMCPRuntime.SessionAsyncHandler,
        teardownMCPControl: W25TeardownMCPControlHandler,
        cleanupLegacyRouting: (UUID, AgentTabSession) async -> Void
    ) async -> Bool {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == expectedSessionID else { return false }
        _ = await w25CleanUpDeletedSessionRuntime(
            session: session, action: action, registry: registry, approvalStore: approvalStore,
            localOnlyWhileCurrent: nil, cancelPersistedLoad: cancelPersistedLoad,
            teardownApplyEditsSync: teardownApplyEditsSync, teardownMCPControl: teardownMCPControl
        )
        await cleanupLegacyRouting(expectedSessionID, session)
        return scope.sessions[tabID] === session
    }

    func w25PrepareSessionForDeletion(
        tabID: UUID, expectedSessionID: UUID?, approvalStore: ApplyEditsApprovalStore
    ) async throws -> (preparation: W25DeleteSessionPreparation, liveSession: AgentTabSession?) {
        let liveSession = try await scope.administration.prepareSessionForDeletion(
            tabID: tabID, expectedSessionID: expectedSessionID, routeID: routeID, approvalStore: approvalStore
        )
        return (W25DeleteSessionPreparation(hadLiveSession: liveSession != nil, hasDraftIntake: liveSession?.hasDraftIntake == true), liveSession)
    }

    func w25RestoreDirtyAfterFailedDelete(session: AgentTabSession) async {
        scope.administration.restoreDirtyStateAfterFailedDelete(session: session)
    }

    func w25HasRecordedUnsentInputSync(tabID: UUID, workspaceID: UUID, liveSession: AgentTabSession?) -> Bool {
        liveSession?.hasDraftIntake == true || scope.drafts.unsentTextStore.hasRecordedInput(for: tabID, in: workspaceID)
    }

    func w25CheckCommittedTargetAdmission(tabID: UUID, sessionID: UUID) async -> Bool {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID,
              session.qualifiedRestorationReadiness.isAuthoritative
        else { return false }
        return session.operationAdmissionFailureMessage == nil
    }

    func w25HasUnpublishedCarrier(handle: AgentSessionCreationHandle) async -> Bool {
        handle.session.unpublishedCarrier != nil
    }

    func w25BeginSessionRestorationRetry(
        tabID: UUID, expectedSession: AgentTabSession?, cancelPersistedLoad: AgentTabSession.SessionCallback? = nil
    ) async -> (session: AgentTabSession, token: AgentSessionRestorationBindingToken?, snapshot: W25TabSessionSnapshot)? {
        guard let result = scope.administration.beginSessionRestorationRetry(
            tabID: tabID,
            expectedSession: expectedSession,
            cancelPersistedLoad: cancelPersistedLoad ?? { session in
                session.persistedLoadTask?.cancel()
                session.persistedLoadTask = nil
            }
        ) else { return nil }
        scope.noteDirectoryStateChanged(for: result.session)
        w25_refreshSnapshotCache(for: result.session)
        let snapshot = w25_makeTabSessionSnapshot(result.session)
        return (result.session, result.token, snapshot)
    }

    func w25FinishSessionRestorationRetry(
        tabID: UUID, session: AgentTabSession, expectedToken: AgentSessionRestorationBindingToken?
    ) async -> (isAuthoritative: Bool, shouldApplyBindings: Bool) {
        if scope.administration.isSessionRestorationAuthoritative(tabID: tabID, session: session, expectedToken: expectedToken) {
            return (true, true)
        }
        let stillMatches = scope.sessions[tabID] === session && session.currentRestorationBindingToken == expectedToken
        return (false, stillMatches)
    }

    func w25CreationHandleIsCurrent(_ handle: AgentSessionCreationHandle) async -> Bool {
        handle.session.creationHandleIsCurrent(handle)
    }

    func w25InitializeUnboundForegroundDraftSync(_ draft: AgentTabSession) {
        draft.initializeUnboundConversation(isForegroundDraft: true)
    }

    func w25AliasComposerSubmissionSync(composerClaim: AgentSessionComposerSubmitClaim, handle: AgentSessionCreationHandle) -> Bool {
        scope.submissions.alias(composerClaim, to: handle.session, requirement: .creation(handle))
    }

    func w25CommitFirstSendCreation(_ handle: AgentSessionCreationHandle, claim: AgentSessionComposerSubmitClaim) async -> AgentSessionSaveCoreResult {
        w25_installLockBackedPersistenceSaverIfNeeded()
        let result = await scope.submissions.commitFirstSendCreation(handle, claim: claim)
        scope.noteDirectoryStateChanged(for: handle.session)
        w25_refreshSnapshotCache(for: handle.session)
        return result
    }

    func w25FinalizeCapturedFreshCreationSync(
        session: AgentTabSession, claim: AgentSessionCreationClaim, tabActiveAgentSessionID: UUID?, tabName: String
    ) -> AgentSessionCreationHandle? {
        guard let handle = claim.creationHandle, session.creationHandleIsCurrent(handle) else { return nil }
        if tabActiveAgentSessionID == nil {
            session.unpublishedCarrier = .init(ownerID: handle.ownerID, displayName: tabName)
        }
        w25_refreshSnapshotCache(for: session)
        return handle
    }

    func w25RequireCurrentCreationPreparationSync(_ handle: AgentSessionCreationHandle, isCurrentCreation: Bool) throws {
        guard isCurrentCreation, handle.session.creationHandleIsCurrent(handle) else {
            throw MCPError.invalidParams("This session's creation owner changed. Open the retained session or create a new one.")
        }
    }

    func w25RuntimeCommandSync(
        sessionID: UUID, requirement: AgentSessionRuntimeStore.CommandRequirement = .restored
    ) throws -> AgentSessionRuntimeStore.Command? {
        guard let writer = try Self.w25RuntimeWriterSync(sessionID: sessionID) else { return nil }
        guard writer.scope === scope else { throw AgentModeViewModel.PersistentBindingMutationError.staleTransition }
        return try writer.admitCommand(requirement).get()
    }

    static func w25RuntimeWriterSync(sessionID: UUID, expectedWorkspaceID: UUID? = nil) throws -> AgentSessionRuntimeStore.Writer? {
        switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID) {
        case .unavailable(.absent): return nil
        case .unavailable, .conflicting: throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        case let .unique(writer): return writer
        }
    }

    func w25RequireLocalMCPRuntimeWriterSync(sessionID: UUID, expectedWorkspaceID: UUID?) throws {
        if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: sessionID, expectedWorkspaceID: expectedWorkspaceID
        ), writer.scope !== scope {
            if AgentMCPCanonicalSessionResolver.isDetachedCanonicalHost(writer) {
                throw MCPError.invalidParams("The Agent session is owned by a detached background runtime host; control it by session_id or reopen its workspace.")
            }
            throw MCPError.invalidParams("The Agent session is owned by another window's runtime; target it from that window.")
        }
    }

    func w25RequireSessionConfigurationAdmission(
        tabID: UUID, creationHandle: AgentSessionCreationHandle?,
        requireCurrentCreation: W25CreationRequirement,
        admitCommand: W25CommandAdmitter
    ) async throws {
        guard let session = scope.sessions[tabID] else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        try scope.administration.requireSessionConfigurationAdmission(
            session, creationHandle: creationHandle, requireCurrentCreation: requireCurrentCreation, admitCommand: admitCommand
        )
    }

    func w25CreationHandleMatchesTab(
        tabID: UUID, sessionID: UUID, workspaceID: UUID, creationHandle: AgentSessionCreationHandle?
    ) async -> Bool {
        guard let creationHandle, let session = scope.sessions[tabID],
              creationHandle.session === session,
              creationHandle.bindingToken.bindingIdentity.sessionID == sessionID,
              creationHandle.workspaceID == workspaceID
        else { return false }
        return true
    }

    func w25RequireSessionConfigurationAdmissionSync(
        _ session: AgentTabSession, creationHandle: AgentSessionCreationHandle?,
        requireCurrentCreation: W25CreationRequirement,
        admitCommand: W25CommandAdmitter
    ) throws {
        try scope.administration.requireSessionConfigurationAdmission(
            session, creationHandle: creationHandle, requireCurrentCreation: requireCurrentCreation, admitCommand: admitCommand
        )
    }

    func w25RequireSessionConfigurationAdmission(
        _ session: AgentTabSession,
        creationHandle: AgentSessionCreationHandle?,
        isCurrentCreation: Bool
    ) async throws {
        try scope.administration.requireSessionConfigurationAdmission(
            session,
            creationHandle: creationHandle,
            requireCurrentCreation: { handle in
                try self.w25RequireCurrentCreationPreparationSync(handle, isCurrentCreation: isCurrentCreation)
            },
            admitCommand: { sessionID, requirement in
                try self.w25RuntimeCommandSync(sessionID: sessionID, requirement: requirement)
            }
        )
    }

    func w25FailSessionCreation(
        _ handle: AgentSessionCreationHandle?,
        message: String,
        isCurrentCreation: Bool
    ) async {
        scope.administration.failSessionCreation(
            handle,
            message: message,
            isCurrentCreation: { _ in isCurrentCreation }
        )
    }

    func w25CaptureSessionCreationRetry(
        for session: AgentTabSession,
        isCurrentCreation: @escaping @MainActor @Sendable (AgentSessionCreationHandle) -> Bool
    ) async -> AgentSessionCreationHandle? {
        guard scope.sessions[session.tabID] === session,
              let handle = session.captureCreationRetryHandle()
        else { return nil }
        w25_refreshSnapshotCache(for: session)
        guard await isCurrentCreation(handle),
              scope.sessions[session.tabID] === session,
              session.creationHandleIsCurrent(handle)
        else { return nil }
        return handle
    }

    func w25FailSessionCreationSync(
        _ handle: AgentSessionCreationHandle?, message: String, isCurrentCreation: W25CreationCheck
    ) {
        scope.administration.failSessionCreation(handle, message: message, isCurrentCreation: isCurrentCreation)
    }

    func w25CaptureSessionCreationRetrySync(
        for session: AgentTabSession, isCurrentCreation: W25CreationCheck
    ) -> AgentSessionCreationHandle? {
        scope.administration.captureSessionCreationRetry(for: session, isCurrentCreation: isCurrentCreation)
    }

    // MARK: - Session Link Local Input & MCP Resident

    func w25LocalInputSnapshot(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) async -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        w25LinkExecution.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
    }

    func w25LocalInputSnapshotSync(for endpoint: DomainAgentSessionLinkEndpointIdentity, includeRecords: Bool) -> AgentSessionLinkRetainedLocalInputIndex.Snapshot? {
        w25LinkExecution.agentSessionLinkLocalInputSnapshot(for: endpoint, includeRecords: includeRecords)
    }

    static func w25IsMCPResidentAppOwned(_ session: AgentTabSession) -> Bool {
        session.parentSessionID == nil && !session.isMCPOriginated && session.mcpControlContext == nil
    }

    func w25ResolveMCPResidentTargetSync(
        session: AgentTabSession, sessionID: UUID, requiringLoadedState: Bool, activeWorkspaceID: UUID?, window: WindowState?
    ) throws -> MCPResidentTarget? {
        guard Self.w25IsMCPResidentAppOwned(session) else { return nil }
        if session.qualifiedRestorationReadiness.terminalFailure != nil
            || session.qualifiedRestorationReadiness.isCreating
            || session.qualifiedRestorationReadiness.isInterrupted
        {
            throw MCPError.invalidParams(session.restorationAdmissionFailureMessage ?? AgentModeViewModel.mcpResidentTargetError)
        }
        if requiringLoadedState, !session.permitsBoundOperationAndSave {
            return nil
        }
        guard let endpoint = w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, !session.bindingTransitionInProgress,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              activeWorkspaceID == endpoint.workspaceID
        else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        return MCPResidentTarget(session: session, endpoint: endpoint, window: window)
    }

    func w25ActivationTargetIsCurrentSync(
        target: MCPResidentTarget, currentSession: AgentTabSession,
        ownership: AgentSessionMCPRuntime.ControlActivationOwnership, activeWorkspaceID: UUID?
    ) -> Bool {
        target.endpoint.windowID == routeID
            && currentSession === target.session && ownership.matches(currentSession)
            && currentSession.permitsBoundOperationAndSave
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: target.endpoint.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: target.endpoint.sessionID)
            && w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: currentSession.tabID) == target.endpoint
            && activeWorkspaceID == target.endpoint.workspaceID
    }

    func w25PreflightResidentActivation(
        resolved: MCPResidentTarget, admittedWindow: WindowState?,
        requireFence: @escaping @Sendable (MCPResidentTarget, Bool) async throws -> Void
    ) async throws -> MCPResidentTarget? {
        guard !resolved.session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(AgentTabSession.loadingAdmissionFailureMessage)
        }
        guard resolved.session.permitsBoundOperationAndSave else { return nil }
        let target = MCPResidentTarget(session: resolved.session, endpoint: resolved.endpoint, window: admittedWindow)
        let hasLinks = await w25LinkExecution.agentSessionLinkHasActiveOutboundLink(target.endpoint)
        try await requireFence(target, hasLinks)
        return target
    }

    func w25RequireResidentActivationFenceSync(_ target: MCPResidentTarget, authoritativeHasLinks: Bool, isCurrent: Bool) throws {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard isCurrent else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(target.session)
        try w25LinkExecution.mcpRequireResidentLinkFence(target.endpoint, authoritativeHasLinks: authoritativeHasLinks)
    }

    func w25RequireActivationOwnerFenceSync(
        _ target: MCPResidentTarget?, session: AgentTabSession,
        ownership: AgentSessionMCPRuntime.ControlActivationOwnership,
        requireFence: @escaping @Sendable (MCPResidentTarget) async throws -> Void
    ) async throws {
        if let target {
            guard target.session === session else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
            try await requireFence(target)
        } else if case .installed = ownership {
            guard ownership.matches(session) else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        } else if Self.w25IsMCPResidentAppOwned(session) {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
    }

    func w25MCPResidentSnapshotSync(_ target: MCPResidentTarget, isCurrent: Bool, title: String) throws -> AgentRunMCPSnapshot {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard isCurrent, target.session.permitsBoundOperationAndSave else {
            throw MCPError.invalidParams("Live status is not ready for this session binding. Retry agent_run.poll.")
        }
        return Self.w25MCPResidentStatusSnapshot(
            target.session, observation: scope.observation, sessionID: target.endpoint.sessionID, title: title
        )
    }

    static func w25MCPResidentStatusSnapshot(
        _ session: AgentTabSession, observation: AgentSessionObservationRuntime, sessionID: UUID, title: String
    ) -> AgentRunMCPSnapshot {
        if !session.runState.isActive {
            observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        }
        let state = w25StatusProjection(for: session).status
        let status: AgentRunMCPSnapshot.Status = if state == .awaitingUser {
            .waitingForInput
        } else if state == .running {
            .running
        } else {
            switch session.runState == .idle ? session.transcript.turns.last?.terminalState : session.runState {
            case .failed: .failed
            case .cancelled: .cancelled
            default: .completed
            }
        }
        return AgentRunMCPSnapshot(
            sessionID: sessionID, runID: session.runID, tabID: session.tabID, sessionName: title,
            agentRaw: session.selectedAgent.rawValue, agentDisplayName: session.selectedAgent.displayName,
            modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameterSelections: AgentSessionMCPRuntime.snapshotModelParameterSelections(for: session),
            status: status, statusText: session.runningStatusText, latestAssistantPreview: nil, interaction: nil,
            hookGate: session.codexHookGateAudit.map { AgentRunMCPSnapshot.HookGate(audit: $0) },
            transcriptItemCount: max(session.transcriptProjectionCounts.canonicalVisibleRowCount, session.items.count),
            updatedAt: Date(), parentSessionID: nil,
            failureReason: session.lastTerminalCommitRevision.flatMap {
                $0.expectedRunID == session.runID && $0.terminalState.mcpTerminalSnapshotStatus == status ? $0.failureReason : nil
            },
            worktreeBindings: [],
            appActiveWorktreeMerges: session.worktreeMergeOperations.activeWorktreeMergeSummaries,
            worktreeBindingState: .unknown
        )
    }

    func w25MCPResidentOverseerValueSync(
        _ target: MCPResidentTarget, isCurrent: Bool, hasOutboundLinks: Bool, monitorProps: AgentMonitorPillProps?
    ) throws -> Value {
        guard isCurrent else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        let counts = try w25LinkExecution.mcpResidentLaneStateCounts(
            for: target.endpoint, hasOutboundLinks: hasOutboundLinks, props: monitorProps
        )
        let pendingAttention: Int = if let snapshot = w25LinkExecution.agentSessionLinkPassiveNoticesBySessionID[target.endpoint.sessionID],
                                       snapshot.observerEndpoint == target.endpoint
        {
            snapshot.attentionRequests.count
        } else {
            0
        }
        return Self.w25MCPResidentOverseerValue(
            session: target.session, endpoint: target.endpoint, counts: counts, pendingAttentionCount: pendingAttention
        )
    }

    static func w25MCPResidentOverseerValue(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        counts: (idle: Int, running: Int, awaitingUser: Int, unavailable: Int), pendingAttentionCount: Int? = nil
    ) -> Value {
        let pendingAttention: Int = if let pendingAttentionCount {
            pendingAttentionCount
        } else if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: endpoint.sessionID, expectedWorkspaceID: endpoint.workspaceID
        ),
            let snapshot = writer.scope.linkExecution?.agentSessionLinkPassiveNoticesBySessionID[endpoint.sessionID],
            snapshot.observerEndpoint == endpoint
        {
            snapshot.attentionRequests.count
        } else {
            0
        }
        return .object([
            "status": .string(w25StatusProjection(for: session).status.rawValue),
            "context": AgentSessionLinkResponseRenderer.contextLoadValue(w25ObservationContextLoad(for: session)),
            "lane_count": .int(counts.idle + counts.running + counts.awaitingUser + counts.unavailable),
            "lane_states": .object([
                "idle": .int(counts.idle), "running": .int(counts.running),
                "awaiting_user": .int(counts.awaitingUser), "unavailable": .int(counts.unavailable)
            ]),
            "pending_attention": .int(pendingAttention)
        ])
    }

    func w25AgentsMapResidentWriterSync(_ target: MCPResidentTarget) -> AgentSessionRuntimeStore.Command? {
        guard let command = w25LinkExecution.admit(endpoint: target.endpoint),
              command.writer.session === target.session, command.isCurrent
        else { return nil }
        return command
    }

    func w25AgentsMapResidentRefusalSync(_ target: MCPResidentTarget) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        AgentSessionResidentInput(runtime: w25LinkExecution).refusal(for: target.session)
    }

    func w25SubmitBoundTaskInput(
        tabID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity, displayText: String, frame: String,
        workflow: AgentWorkflowDefinition?, attachments: [AgentFileAttachment], externalInputMetadata: AgentExternalInputMetadata?,
        environmentProvider: @escaping W25ManagedInputEnvironmentProvider,
        claimIdleTurn: @escaping W25ResidentIdleTurnClaimer,
        revalidateTarget: (@AgentSessionActor () async -> Bool)? = nil
    ) async throws -> AgentMCPInstructionDispatch {
        try Task.checkCancellation()
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == endpoint.sessionID else {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        guard !session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentBusyError)
        }
        if let revalidateTarget, await !revalidateTarget() {
            throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
        }
        let context = AgentSessionResidentInput.Context(
            environment: { await environmentProvider() },
            claimIdleTurn: { await claimIdleTurn(tabID, endpoint.sessionID) },
            revalidate: revalidateTarget
        )
        let result = await AgentSessionResidentInput(runtime: w25LinkExecution).submit(
            session: session, endpoint: endpoint, displayText: displayText, frame: frame,
            workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
            originatingCommand: nil, context: context,
            targetIsCurrent: { [weak self, weak session] in
                guard let self, let session else { return false }
                return w25LinkExecution.admit(endpoint: endpoint)?.writer.session === session
            }
        )
        switch result {
        case let .refused(_, _, message):
            throw MCPError.invalidParams(message)
        case let .active(route, outcome, _):
            switch outcome {
            case let .delivered(state):
                switch state {
                case .deliveredToWaitingInstruction: return .deliveredIntoWaitingContinuation
                case .queuedFollowUp: return .queuedFollowUp
                case .queuedInterrupt: return route == .claudeInterrupt ? .queuedClaudeInterrupt : .queuedACPInterrupt
                default: return .dispatchedCodexTurn
                }
            case .notAccepted: throw MCPError.invalidParams(AgentModeViewModel.mcpResidentBusyError)
            case .unconfirmed: throw MCPError.invalidParams(AgentModeViewModel.mcpResidentUnconfirmedError)
            }
        case let .idle(outcome, _):
            switch outcome {
            case let .delivered(delivery) where delivery.deliveryState == .runStarted:
                return .startedRun
            case .blocked(.targetStopped):
                throw MCPError.invalidParams(AgentSessionLinkSendFailure.targetStopped.message)
            case .blocked(.targetBusy):
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentBusyError)
            case .blocked(.persistenceFailed):
                throw MCPError.invalidParams("Client task input was not dispatched because its transcript could not be saved. Check the session in the app before retrying.")
            case let .blocked(failure) where failure == .providerSwitchUnconfirmed
                || failure == .providerHandoverDoesNotFit || failure == .providerHandoverNeedsReview:
                throw MCPError.invalidParams("Task input not submitted: provider switch pending. \(failure.message)")
            default:
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentUnconfirmedError)
            }
        }
    }

    func w25SubmitRemoteSessionMessage(
        tabID: UUID, sessionID: UUID, workspaceID: UUID, text: String, attachments: [AgentFileAttachment],
        environmentProvider: @escaping W25ManagedInputEnvironmentProvider,
        claimIdleTurn: @escaping W25ResidentIdleTurnClaimer,
        validateDispatch: @escaping W25ThrowingMainCheck
    ) async throws -> AgentMCPInstructionDispatch {
        try await validateDispatch()
        guard let session = scope.sessions[tabID],
              let endpoint = w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: tabID),
              endpoint.sessionID == sessionID, endpoint.workspaceID == workspaceID
        else { throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError) }
        let frame = AgentMCPResidentTaskEnvelope.frame(text)
        return try await w25SubmitBoundTaskInput(
            tabID: tabID, endpoint: endpoint, displayText: frame, frame: frame, workflow: nil,
            attachments: attachments, externalInputMetadata: nil,
            environmentProvider: environmentProvider, claimIdleTurn: claimIdleTurn,
            revalidateTarget: { [weak self, weak session] in
                guard let self, let session else { return false }
                return (try? await validateDispatch()) != nil
                    && w25LinkExecution.admit(endpoint: endpoint)?.writer.session === session
            }
        )
    }

    func w25AgentsMapSubmitResidentTask(
        tabID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity, incarnation: AgentsMapDirectSend.Target,
        requestID: UUID, text: String, when: AgentsMapDirectSend.SubmitWhen?,
        writer: AgentSessionRuntimeStore.Command, externalInputMetadata: AgentExternalInputMetadata,
        environmentProvider: @escaping W25ManagedInputEnvironmentProvider,
        claimIdleTurn: @escaping W25ResidentIdleTurnClaimer,
        windowIsCurrent: @escaping @MainActor () -> Bool
    ) async -> AgentsMapDirectSend.Response {
        guard let session = scope.sessions[tabID] else {
            return .receipt(
                id: requestID, status: .closedOrMissing, accepted: false, persisted: false, dispatched: false,
                transcriptItemID: nil, target: nil, reason: .init(.targetChanged)
            )
        }
        guard await windowIsCurrent() else {
            return .receipt(
                id: requestID, status: .closedOrMissing, accepted: false, persisted: false, dispatched: false,
                transcriptItemID: nil, target: nil, reason: .init(.targetChanged)
            )
        }
        let context = AgentSessionResidentInput.Context(
            environment: { await environmentProvider() },
            claimIdleTurn: { await claimIdleTurn(tabID, endpoint.sessionID) },
            revalidate: { await windowIsCurrent() }
        )
        return await AgentSessionResidentInput(runtime: w25LinkExecution).submitDirectSend(
            session: session, endpoint: endpoint, incarnation: incarnation, requestID: requestID,
            text: text, when: when, writer: writer, externalInputMetadata: externalInputMetadata,
            context: context,
            targetIsCurrent: { [weak self, weak session] in
                guard let self, let session else { return false }
                return w25LinkExecution.admit(endpoint: endpoint)?.writer.session === session
            }
        )
    }

    // MARK: - Session Link Lanes

    func w25AdmitOversightLaneSpawn(creatorSessionID: UUID) async throws -> DelegationSpawnAdmission.Admission? {
        do {
            return try DelegationSpawnAdmission.admitOrThrow(creatorSessionID: creatorSessionID)
        } catch let MCPError.invalidParams(detail) {
            throw AgentSessionLaneSpawnAdmissionFailure(
                detail: detail ?? "Scoped spawn admission was refused. Call session_admin scope_status to inspect authority and placement."
            )
        }
    }

    func w25FinishOversightLaneSpawn(_ admission: DelegationSpawnAdmission.Admission?) async {
        DelegationSpawnAdmission.finish(admission)
    }

    func w25ValidateNewLaneProvenance(tabID: UUID, sessionID: UUID, creatorSessionID: UUID?) async -> Bool {
        guard let session = scope.sessions[tabID],
              session.activeAgentSessionID == sessionID, session.createdByOverseerSessionID == creatorSessionID,
              session.parentSessionID == nil, !session.isMCPOriginated, session.mcpControlContext == nil
        else { return false }
        return true
    }

    func w25StampNewLaneAutoJoinAndMarkDirty(
        tabID: UUID, creatorSessionID: UUID?, stampScopeID: UUID?, stampLease: DomainDelegationScopeLease?
    ) async -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        if let creatorSessionID, let stampScopeID, let stampLease,
           await AgentSessionLinkRuntimeBridge.shared.delegationScopes.isCurrent(stampLease),
           DelegationSpawnTargetPlacement(
               organizationalParentID: session.organizationalParentID, parentSessionID: session.parentSessionID,
               createdByOverseerSessionID: session.createdByOverseerSessionID, delegationScopeID: session.delegationScopeID
           ).admitsStamp(by: creatorSessionID)
        {
            session.organizationalParentID = creatorSessionID
            session.delegationScopeID = stampScopeID
        }
        session.isDirty = true
        scope.noteDirectoryStateChanged(for: session)
        w25_refreshSnapshotCache(for: session)
        return true
    }

    func w25LaneSelectionMatches(tabID: UUID, selection: AgentSessionLanePolicy.RoleSelection) async -> Bool {
        guard let session = scope.sessions[tabID] else { return false }
        return AgentSessionLanePolicy.matches(selection, session: session)
    }

    func w25FinalizeCreatedLaneToken(tabID: UUID, sessionID: UUID, creatorSessionID: UUID?) async -> AgentSessionRestorationBindingToken? {
        guard let session = scope.sessions[tabID],
              session.activeAgentSessionID == sessionID, session.createdByOverseerSessionID == creatorSessionID,
              session.parentSessionID == nil, session.mcpControlContext == nil, !session.isMCPOriginated,
              case let .authoritative(bindingToken, .freshBindingDurablyCreated) = session.restorationReadiness
        else { return nil }
        return bindingToken
    }

    func w25ChildRetirementRecordsSync(indexEntries: [UUID: AgentSessionIndexEntry]) -> [AgentSessionLaneChildRetirementRecord] {
        let loadedSessionIDs = Set(scope.sessions.values.filter(\.hasLoadedPersistedState).compactMap(\.activeAgentSessionID))
        var records = indexEntries.values.filter { !loadedSessionIDs.contains($0.id) }.map { entry in
            AgentSessionLaneChildRetirementRecord(
                sessionID: entry.id, parentSessionID: entry.parentSessionID,
                blocksRetirement: entry.lastRunStateRaw.flatMap(AgentSessionRunState.init(rawValue:))?.isActive ?? true,
                source: .sessionIndex
            )
        }
        for session in scope.sessions.values {
            guard let sessionID = session.activeAgentSessionID else { continue }
            let indexed = indexEntries[sessionID]
            records.append(.init(
                sessionID: sessionID,
                parentSessionID: session.hasLoadedPersistedState ? session.parentSessionID : session.parentSessionID ?? indexed?.parentSessionID,
                blocksRetirement: !Self.w25LaneSessionIsQuiescent(session),
                source: session.hasLoadedPersistedState ? .hydratedSession : .unhydratedSession
            ))
        }
        return records
    }

    func w25LaneProvenanceSync(for endpoint: DomainAgentSessionLinkEndpointIdentity, indexEntries: [UUID: AgentSessionIndexEntry]) -> UUID? {
        guard w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = scope.sessions[endpoint.tabID], session.activeAgentSessionID == endpoint.sessionID
        else { return nil }
        return session.hasLoadedPersistedState ? session.createdByOverseerSessionID : indexEntries[endpoint.sessionID]?.createdByOverseerSessionID
    }

    func w25LaneIsQuiescentAndRetirableSync(
        endpoint: DomainAgentSessionLinkEndpointIdentity, indexEntries: [UUID: AgentSessionIndexEntry]
    ) -> Bool {
        guard w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = scope.sessions[endpoint.tabID], session.activeAgentSessionID == endpoint.sessionID,
              Self.w25LaneSessionIsQuiescent(session),
              !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                  of: endpoint.sessionID, in: w25ChildRetirementRecordsSync(indexEntries: indexEntries)
              )
        else { return false }
        return true
    }

    private static func w25LaneSessionIsQuiescent(_ session: AgentTabSession) -> Bool {
        !session.runState.isActive && session.waitingPrompt == nil && w25PendingInteractionKind(for: session) == nil
            && !session.isComposerSubmissionInFlight && !session.mcpFollowUpRunPending && !session.terminalCommitInProgress
            && session.pendingInstructions.isEmpty && session.pendingACPSteeringInstructions.isEmpty
            && session.pendingClaudeSteeringInstructions.isEmpty && session.oversight.pendingAutoWake == nil
    }

    // MARK: - Session Link Model Configuration

    func w25ModelIdentity(workspaceID: UUID, tabID: UUID, sessionID: UUID) async -> AgentSessionLifecycleAuthority.Identity? {
        w25ModelIdentitySync(workspaceID: workspaceID, tabID: tabID, sessionID: sessionID)
    }

    func w25ModelIdentitySync(workspaceID: UUID, tabID: UUID, sessionID: UUID) -> AgentSessionLifecycleAuthority.Identity? {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID else { return nil }
        return AgentSessionLifecycleAuthority.Identity(
            workspaceID: workspaceID, tabID: tabID, sessionID: sessionID,
            persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
            bindingTransitionGeneration: session.bindingTransitionGeneration
        )
    }

    func w25ModelConfigurationSnapshotSync(
        for session: AgentTabSession, selection: AgentModelCatalogRuntime.Selection
    ) -> W25ModelConfigurationSnapshot? {
        guard scope.sessions[session.tabID] === session else { return nil }
        return W25ModelConfigurationSnapshot(
            tabID: session.tabID, selectedModelRaw: session.selectedModelRaw,
            selectedReasoningEffortRaw: session.selectedReasoningEffortRaw, displayName: selection.option.displayName
        )
    }

    // MARK: - Session Links

    static func w25SignalCandidateReadinessChangedSync() {
        AgentSessionLinkCandidateReadinessSignal.didChange()
    }

    static func w25NotifyLocationChangedSync(endpoint: DomainAgentSessionLinkEndpointIdentity) {
        AgentSessionLinkLocationInvalidationSink.locationChanged(forExactTargetEndpoints: [endpoint])
    }

    func w25NeedsPersistedHydration(tabID: UUID) async -> Bool {
        guard let existing = scope.sessions[tabID] else { return true }
        return !existing.hasLoadedPersistedState && existing.persistedLoadTask == nil
    }

    func w25SessionLinkCandidateForTabSync(
        tabID: UUID, windowID: Int, identity: AgentSessionLifecycleAuthority.Identity, tabName: String,
        isWindowClosing: Bool, includeLocation: Bool,
        fallbackWorktreeLabel: (UUID) -> String?, fallbackWorkspaceName: (UUID) -> String?
    ) -> AgentSessionLinkEndpointCandidate? {
        guard let session = scope.sessions[tabID] else { return nil }
        return w25SessionLinkCandidateSync(
            session: session, windowID: windowID, identity: identity, tabName: tabName, providerDisplayName: nil,
            isWindowClosing: isWindowClosing, includeLocation: includeLocation,
            fallbackWorktreeLabel: fallbackWorktreeLabel, fallbackWorkspaceName: fallbackWorkspaceName
        )
    }

    func w25ObservationSnapshotSync(
        for candidate: AgentSessionLinkEndpointCandidate,
        subagentCounts: (running: Int, finished: Int)?, children: [DomainAgentSessionLaneBoard.Child]
    ) -> DomainAgentSessionObservationSnapshot {
        guard let session = scope.sessions[candidate.tabID] else {
            return DomainAgentSessionObservationSnapshot(
                sessionID: candidate.sessionID, displayName: candidate.displayName,
                providerDisplayName: candidate.providerDisplayName, status: .idle,
                board: DomainAgentSessionLaneBoard(
                    runOutcome: .none, failureReason: nil,
                    sendBlockers: [AgentModeViewModel.SendBlocker.sessionUnavailable.rawValue],
                    subagentRunning: 0, subagentFinished: 0
                ),
                idleForSend: false, pendingInteractionKind: nil,
                latestVisibleAssistantPreview: nil, visibleRowCount: 0, lastActivityAt: Date()
            )
        }
        return Self.w25ObservationSnapshot(for: session, candidate: candidate, subagentCounts: subagentCounts, children: children)
    }

    func w25StatusProjectionSync(for candidate: AgentSessionLinkEndpointCandidate) -> AgentSessionLinkStatusProjection? {
        guard let session = scope.sessions[candidate.tabID] else { return nil }
        return Self.w25StatusProjection(for: session)
    }

    func w25SessionLinkCandidateSync(
        session: AgentTabSession, windowID: Int, identity: AgentSessionLifecycleAuthority.Identity,
        tabName: String, providerDisplayName: String?, isWindowClosing: Bool, includeLocation: Bool,
        fallbackWorktreeLabel: (UUID) -> String?, fallbackWorkspaceName: (UUID) -> String?
    ) -> AgentSessionLinkEndpointCandidate? {
        guard let sessionID = identity.sessionID else { return nil }
        let locationLabel: String? = if includeLocation {
            w25OversightLocationLabel(
                for: session, workspaceID: identity.workspaceID,
                fallbackWorktreeLabel: fallbackWorktreeLabel, fallbackWorkspaceName: fallbackWorkspaceName
            )
        } else {
            nil
        }
        return AgentSessionLinkEndpointCandidate(
            windowID: windowID, workspaceID: identity.workspaceID, tabID: identity.tabID, sessionID: sessionID,
            persistentBindingGeneration: identity.persistentBindingGeneration,
            bindingTransitionGeneration: identity.bindingTransitionGeneration,
            isTopLevel: session.parentSessionID == nil, hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isClosing: isWindowClosing || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
            isMCPControlled: session.mcpControlContext != nil, isMCPOriginated: session.isMCPOriginated,
            roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                taskLabelKind: session.mcpControlContext?.taskLabelKind
            ),
            displayName: tabName, providerDisplayName: providerDisplayName ?? session.selectedAgent.displayName,
            locationLabel: locationLabel, restorationReadiness: session.qualifiedRestorationReadiness,
            isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
            parentSessionID: session.parentSessionID, createdByOverseerSessionID: session.createdByOverseerSessionID
        )
    }

    func w25LocationProjectionSync(
        forTabID tabID: UUID, fallbackWorktreeLabel: (UUID) -> String?, fallbackWorkspaceName: (UUID) -> String?
    ) -> AgentSessionLinkLocationProjection? {
        guard let endpoint = w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: tabID),
              let session = scope.sessions[tabID]
        else { return nil }
        let label = w25OversightLocationLabel(
            for: session, workspaceID: endpoint.workspaceID,
            fallbackWorktreeLabel: fallbackWorktreeLabel, fallbackWorkspaceName: fallbackWorkspaceName
        )
        return AgentSessionLinkLocationProjection(endpoint: endpoint, label: label)
    }

    private func w25OversightLocationLabel(
        for session: AgentTabSession, workspaceID: UUID,
        fallbackWorktreeLabel: (UUID) -> String?, fallbackWorkspaceName: (UUID) -> String?
    ) -> String {
        w25LinkExecution.canonicalOversightLocationLabel(for: session) ?? AgentMonitorLocationLabelFormatter.label(
            worktreeLabel: fallbackWorktreeLabel(session.tabID), workspaceName: fallbackWorkspaceName(workspaceID)
        )
    }

    func w25IsCanonicalIndependentHostSync() -> Bool {
        isCanonicalIndependentHost
    }

    func w25RebuildSubagentCensusSync(
        activeWorkspaceID: UUID, persistedMeta: [AgentSessionMeta],
        ownerValidatedSessionIndex: [UUID: AgentSessionIndexEntry], tabs: AgentSessionLinkSubagentCensus.TabMembership,
        reconcileLiveObservers: Bool, carrierTabIDs: Set<UUID>, onRunStateChanged: @escaping @Sendable () -> Void
    ) -> AgentSessionLinkSubagentCensus? {
        guard !isCanonicalIndependentHost else { return nil }
        let live = scope.store.censusSessions(workspaceID: activeWorkspaceID) { session in
            scope.sessions[session.tabID] === session && !carrierTabIDs.contains(session.tabID)
        }
        if reconcileLiveObservers {
            var next: [UUID: AnyCancellable] = [:]
            for session in live {
                next[session.tabID] = session.runStateDidChangeSignal.sink { _ in onRunStateChanged() }
            }
            w25Aux.childRunSubscriptions = next
        }
        return AgentSessionLinkSubagentCensus(
            metadata: persistedMeta, entries: ownerValidatedSessionIndex, sessions: live, tabs: tabs
        )
    }

    func w25ClearSubagentCensusSubscriptions() {
        w25Aux.childRunSubscriptions.removeAll()
    }

    func w25AutoWakeOnUpdatesEnabledSync(tabID: UUID, sessionID: UUID) -> Bool {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID else { return false }
        return session.oversight.autoWakeOnUpdates
    }

    func w25AutoWakeTargetSessionIDsSync(tabID: UUID, sessionID: UUID) -> Set<UUID> {
        guard let session = scope.sessions[tabID], session.activeAgentSessionID == sessionID else { return [] }
        return session.oversight.autoWakeTargetSessionIDs
    }

    func w25SetWakePolicySync(
        _ change: AgentSessionLinkExecutionRuntime.WakePolicyChange, for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        _ = scope.persistence
        let changed = w25LinkExecution.setWakePolicy(change, for: endpoint)
        if changed, let session = scope.sessions[endpoint.tabID] {
            w25_refreshSnapshotCache(for: session)
            let pending = scope.presentation.monitorProps(for: endpoint).map {
                w25LinkExecution.agentSessionLinkPendingUpdatesProjection(for: endpoint, outbound: $0.outbound)
            }
            w25SnapshotCache.withLock { cache in
                cache.pendingUpdatesByEndpoint[endpoint] = pending
            }
        }
        return changed
    }

    func w25OversightPolicySnapshotSync(for session: AgentTabSession) -> W25OversightPolicySnapshot? {
        guard scope.sessions[session.tabID] === session, let id = session.activeAgentSessionID else { return nil }
        let policy = session.oversight
        return W25OversightPolicySnapshot(
            tabID: session.tabID, sessionID: id,
            autoWakeOnUpdates: policy.autoWakeOnUpdates, autoWakeTargetSessionIDs: policy.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: policy.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: policy.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: policy.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: policy.periodicIdleWakeIntervalSeconds
        )
    }

    func w25SetWaitingOnSync(_ waitingOn: DomainAgentSessionWaitingOn?, for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint,
              let session = scope.sessions[endpoint.tabID]
        else { return false }
        guard session.oversight.waitingOn != waitingOn else { return true }
        session.oversight.waitingOn = waitingOn
        session.monitorObservationSignal.send(())
        return true
    }

    func w25InstallLinkObservationSync(
        for candidate: AgentSessionLinkEndpointCandidate,
        subagentCensusChanged: PassthroughSubject<Set<UUID>, Never>,
        onChange: @escaping AgentTabSession.VoidCallback
    ) -> AgentSessionLinkObservationToken? {
        guard let session = scope.sessions[candidate.tabID], session.activeAgentSessionID == candidate.sessionID else { return nil }
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        let publishers: [AnyPublisher<Void, Never>] = [
            session.runStateDidChangeSignal.map { _ in () }.eraseToAnyPublisher(),
            session.itemsDidChangeSignal.eraseToAnyPublisher()
        ] + session.interactionStatePublishers(includeHookGate: false) + [
            session.monitorObservationSignal.eraseToAnyPublisher(),
            subagentCensusChanged.filter { $0.contains(candidate.sessionID) }.map { _ in () }.eraseToAnyPublisher()
        ]
        let cancellable = Publishers.MergeMany(publishers)
            .prepend(())
            .sink { _ in
                Task { @AgentSessionActor in
                    guard !invalidated.withLock({ $0 }) else { return }
                    onChange()
                }
            }
        return AgentSessionLinkObservationToken {
            invalidated.withLock { $0 = true }
            cancellable.cancel()
        }
    }

    func w25StoreMonitorProjectionSync(_ props: AgentMonitorPillProps, for endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        var props = w25OverlayAutoWakePolicySync(props, endpoint: endpoint)
        props.endpoint = endpoint
        let pending = w25LinkExecution.agentSessionLinkPendingUpdatesProjection(for: endpoint, outbound: props.outbound)
        w25SnapshotCache.withLock { cache in
            cache.pendingUpdatesByEndpoint[endpoint] = pending
        }
        return scope.presentation.storeMonitorProjection(props, for: endpoint)
    }

    func w25MonitorPropsSync(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentMonitorPillProps? {
        scope.presentation.monitorProps(for: endpoint)
    }

    func w25ObserverEndpointSync(tabID: UUID) -> DomainAgentSessionLinkEndpointIdentity? {
        w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: tabID)
    }

    func w25ObserverEndpointIfMatchingSync(tabID: UUID, expectedSessionID: UUID) -> DomainAgentSessionLinkEndpointIdentity? {
        guard scope.sessions[tabID]?.activeAgentSessionID == expectedSessionID else { return nil }
        return w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: tabID)
    }

    func w25OversightRoleSync(
        tabID: UUID, expectedSessionID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity?
    ) -> (overseeingCount: Int, isOverseen: Bool) {
        guard scope.sessions[tabID]?.activeAgentSessionID == expectedSessionID,
              let endpoint, let props = scope.presentation.monitorProps(for: endpoint), props.endpoint == endpoint
        else { return (0, false) }
        return (props.outbound.count, props.hasInbound)
    }

    func w25OversightRolesSync(
        tabs: [(workspaceID: UUID, tabID: UUID, expectedSessionID: UUID)]
    ) -> [UUID: (overseeingCount: Int, isOverseen: Bool)] {
        guard !tabs.isEmpty, !scope.presentation.monitorPropsByEndpoint.isEmpty else { return [:] }
        let linkRouteID = w25LinkExecution.routeID
        var roles: [UUID: (overseeingCount: Int, isOverseen: Bool)] = [:]
        for entry in tabs {
            guard let session = scope.sessions[entry.tabID], session.activeAgentSessionID == entry.expectedSessionID else { continue }
            let identity = AgentSessionLifecycleAuthority.Identity(
                workspaceID: entry.workspaceID, tabID: entry.tabID, sessionID: entry.expectedSessionID,
                persistentBindingGeneration: session.persistentSessionBindingIdentity?.generation,
                bindingTransitionGeneration: session.bindingTransitionGeneration
            )
            roles[entry.tabID] = w25OversightRoleSync(
                tabID: entry.tabID, expectedSessionID: entry.expectedSessionID,
                endpoint: identity.monitorEndpoint(windowID: linkRouteID)
            )
        }
        return roles
    }

    func w25OverlayAutoWakePolicySync(_ props: AgentMonitorPillProps, endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentMonitorPillProps {
        guard let session = scope.sessions[endpoint.tabID], session.activeAgentSessionID == endpoint.sessionID else { return props }
        let oversight = session.oversight
        var overlaid = props
        overlaid.autoWakeOnUpdatesEnabled = oversight.autoWakeOnUpdates
        overlaid.autoWakeTargetSessionIDs = oversight.autoWakeTargetSessionIDs
        overlaid.routineWakeIntervalEnabled = oversight.routineWakeIntervalEnabled
        overlaid.routineWakeIntervalSeconds = oversight.normalizedRoutineWakeIntervalSeconds
        overlaid.periodicIdleWakeEnabled = oversight.periodicIdleWakeEnabled
        overlaid.periodicIdleWakeIntervalSeconds = AgentSessionLinkPeriodicWakeInterval.normalized(oversight.periodicIdleWakeIntervalSeconds)
        guard !props.outbound.isEmpty else { return overlaid }
        let outbound = props.outbound.map { row in
            let reference = DomainAgentSessionLinkReference(linkID: row.linkID, generation: row.generation)
            let projection: AgentSessionLinkAutoWakeSnoozeProjection? = switch w25LinkExecution.agentSessionLinkAutoWakeSnoozeProjection(
                endpoint: endpoint, targetSessionID: row.targetSessionID, expectedReference: reference
            ) {
            case let .success(value): value
            case .failure: nil
            }
            return row.withAutoWakeState(
                snooze: projection.map {
                    AgentMonitorAutoWakeSnoozeState(
                        expiresAt: Date(timeIntervalSince1970: $0.expiresAt.timeIntervalSince1970.rounded()),
                        origin: $0.origin
                    )
                },
                isEffectivelySelected: oversight.isLaneEffectivelySelected(targetSessionID: row.targetSessionID)
            )
        }
        guard outbound != props.outbound else { return overlaid }
        var rebuilt = AgentMonitorPillProps(
            sessionID: overlaid.sessionID, endpoint: overlaid.endpoint, outbound: outbound,
            inbound: overlaid.inbound, recentNotices: overlaid.recentNotices, canAddReason: overlaid.canAddReason,
            autoWakeOnUpdatesEnabled: overlaid.autoWakeOnUpdatesEnabled,
            autoWakeTargetSessionIDs: overlaid.autoWakeTargetSessionIDs,
            autoWakeUnavailableReason: overlaid.autoWakeUnavailableReason,
            routineWakeIntervalEnabled: overlaid.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: overlaid.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: overlaid.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: overlaid.periodicIdleWakeIntervalSeconds,
            pendingUpdates: overlaid.pendingUpdates, overseerBootstrapState: overlaid.overseerBootstrapState,
            persistence: overlaid.persistence
        )
        rebuilt.readOnlyAutoApprovalEnabled = overlaid.readOnlyAutoApprovalEnabled
        rebuilt.selfDisplayName = overlaid.selfDisplayName
        rebuilt.messagesPeers = overlaid.messagesPeers
        return rebuilt
    }

    func w25ClosedBindingTabIDsSync(previous: [UUID: AgentTabSession]) -> [UUID] {
        previous.compactMap { tabID, session in
            guard session.activeAgentSessionID != nil else { return nil }
            guard let current = scope.sessions[tabID] else { return tabID }
            return current === session && scope.isPendingRemoval(session) ? tabID : nil
        }
    }

    func w25NotifyBindingEndedSync(tabIDs: [UUID]) {
        let hostRouteID = routeID
        for tabID in tabIDs {
            AgentSessionLinkInvalidationSink.bindingEnded(windowID: hostRouteID, tabID: tabID, reason: .tabClosed)
        }
    }

    func w25LiveEndpointsSync() -> Set<DomainAgentSessionLinkEndpointIdentity> {
        Set(scope.sessions.keys.compactMap { w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: $0) })
    }

    func w25PrunePromptStateAndReturnLiveEndpointsSync() -> Set<DomainAgentSessionLinkEndpointIdentity> {
        let liveEndpoints = w25LiveEndpointsSync()
        for endpoint in scope.presentation.monitorProjectionStorage.keys where !liveEndpoints.contains(endpoint) {
            scope.presentation.monitorProjectionStorage[endpoint] = nil
        }
        w25LinkExecution.agentSessionLinkPrunePromptState(liveSessionIDs: Set(scope.sessions.values.compactMap(\.activeAgentSessionID)))
        return liveEndpoints
    }

    func w25EligibilityInputSync(
        for session: AgentTabSession, tabID: UUID,
        identityProvider: (UUID, UUID) -> AgentSessionLifecycleAuthority.Identity?
    ) -> AgentSessionLinkEndpointEligibility.Input {
        let identity = session.activeAgentSessionID.flatMap { identityProvider(tabID, $0) }
        return AgentSessionLinkEndpointEligibility.Input(
            hasDurableBinding: identity?.persistentBindingGeneration != nil,
            hasLoadedPersistedState: session.hasLoadedPersistedState && !session.bindingTransitionInProgress
                && session.qualifiedRestorationReadiness.permitsBoundOperationAndSave,
            isChildSession: session.parentSessionID != nil,
            isMCPControlled: session.mcpControlContext != nil, isMCPOriginated: session.isMCPOriginated,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            isClosing: session.activeAgentSessionID.map { AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: $0) } ?? false,
            isDeletionInProgress: session.activeAgentSessionID.map { AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: $0) } ?? false
        )
    }

    func w25CurrentMonitorPillPropsSync(
        tabID: UUID, persistence: AgentSessionOversightPersistencePresentation,
        identityProvider: (UUID, UUID) -> AgentSessionLifecycleAuthority.Identity?
    ) -> AgentMonitorPillProps {
        guard let session = scope.sessions[tabID], let sessionID = session.activeAgentSessionID else {
            return AgentMonitorPillProps.empty.withPersistence(persistence, eligibilityReason: AgentMonitorPillProps.empty.canAddReason)
        }
        let endpoint = w25LinkExecution.agentSessionLinkObserverEndpoint(tabID: tabID)
        let published = endpoint.flatMap { scope.presentation.monitorProps(for: $0) }
        var props = AgentModeViewModel.monitorPillProps(
            sessionID: sessionID, published: published, currentEndpoint: endpoint,
            eligibility: w25EligibilityInputSync(for: session, tabID: tabID, identityProvider: identityProvider),
            roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                taskLabelKind: session.mcpControlContext?.taskLabelKind
            ),
            persistence: persistence
        )
        if let endpoint {
            props = w25OverlayAutoWakePolicySync(props, endpoint: endpoint)
            props.pendingUpdates = w25LinkExecution.agentSessionLinkPendingUpdatesProjection(for: endpoint, outbound: props.outbound)
            props.overseerBootstrapState = w25LinkExecution.agentSessionLinkBootstrapState(for: endpoint)
        }
        return props
    }

    func w25CurrentSessionOwnsTabSync(_ session: AgentTabSession, currentTabID: UUID?) -> Bool {
        scope.sessions[session.tabID] === session && currentTabID == session.tabID
    }

    func w25ActivateOverseerSync(for endpoint: DomainAgentSessionLinkEndpointIdentity, expected: AgentSessionOverseerBootstrapState) -> Bool {
        w25LinkExecution.agentSessionLinkActivateOverseer(for: endpoint, expected: expected)
    }

    // MARK: - Pure Session Link Projections (Runtime Actor)

    static func w25StatusProjection(for session: AgentTabSession) -> AgentSessionLinkStatusProjection {
        let pendingInteraction = w25PendingInteractionKind(for: session)
        return AgentSessionLinkStatusProjection(
            status: w25LinkStatus(for: session, pendingInteraction: pendingInteraction),
            pendingInteractionKind: pendingInteraction, lastActivityAt: session.lastActivityAt
        )
    }

    static func w25ObservationSnapshot(
        for session: AgentTabSession, candidate: AgentSessionLinkEndpointCandidate,
        subagentCounts: (running: Int, finished: Int)?, children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionObservationSnapshot {
        let projection = w25StatusProjection(for: session)
        let blockers = AgentModeViewModel.sendBlockers(w25SendReadinessInputs(session: session, candidate: candidate, status: projection.status))
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID, displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName, status: projection.status,
            board: w25LaneBoard(for: session, blockers: blockers, subagentCounts: subagentCounts, children: children),
            idleForSend: blockers.isEmpty, waitingOn: session.oversight.waitingOn,
            pendingInteractionKind: projection.pendingInteractionKind, pendingApprovalID: session.pendingApproval?.id,
            latestVisibleAssistantPreview: w25LatestVisibleAssistantPreview(for: session),
            visibleRowCount: session.transcriptCanonicalVisibleRowCount, lastActivityAt: session.lastActivityAt,
            context: w25ObservationContextLoad(for: session)
        )
    }

    static func w25LaneBoard(
        for session: AgentTabSession, blockers: [AgentModeViewModel.SendBlocker],
        subagentCounts: (running: Int, finished: Int)?, children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionLaneBoard {
        let runOutcome: DomainAgentSessionLaneBoard.RunOutcome = switch session.runState {
        case .idle: .none
        case .running: .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: .awaitingUser
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
        let stampedReason = session.lastTerminalCommitRevision.flatMap { revision -> DomainAgentRunSnapshot.FailureReason? in
            revision.terminalState == session.runState ? revision.failureReason : nil
        }
        return DomainAgentSessionLaneBoard(
            runOutcome: runOutcome,
            failureReason: AgentModeViewModel.laneFailureReason(for: session.runState, stamped: stampedReason),
            sendBlockers: blockers.map(\.rawValue),
            subagentRunning: subagentCounts?.running ?? 0, subagentFinished: subagentCounts?.finished ?? 0,
            subagentCountsKnown: subagentCounts != nil, children: children
        )
    }

    static func w25ObservationContextLoad(for session: AgentTabSession) -> DomainAgentSessionContextLoad? {
        session.observationContextLoad
    }

    static func w25PendingInteractionKind(for session: AgentTabSession) -> DomainAgentSessionLinkPendingInteractionKind? {
        if session.pendingApproval != nil {
            return .approval
        }
        if session.pendingPermissionsRequest != nil {
            return .permission
        }
        if session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil {
            return .review
        }
        if session.pendingAskUser != nil {
            return .question
        }
        if session.pendingUserInputRequest != nil || session.pendingMCPElicitationRequest != nil {
            return .input
        }
        return nil
    }

    static func w25LinkStatus(
        for session: AgentTabSession, pendingInteraction: DomainAgentSessionLinkPendingInteractionKind?
    ) -> DomainAgentSessionLinkStatus {
        if pendingInteraction != nil || session.waitingPrompt != nil {
            return .awaitingUser
        }
        switch session.runState {
        case .running: return .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: return .awaitingUser
        case .idle, .completed, .cancelled, .failed: return .idle
        }
    }

    static func w25SendReadinessInputs(
        session: AgentTabSession, candidate: AgentSessionLinkEndpointCandidate, status: DomainAgentSessionLinkStatus
    ) -> AgentModeViewModel.SendReadinessInputs {
        AgentModeViewModel.SendReadinessInputs(
            status: status,
            runStateIsActive: session.runState.isActive || AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session),
            hasLoadedPersistedState: session.hasLoadedPersistedState,
            bindingTransitionInProgress: session.bindingTransitionInProgress,
            terminalCommitInProgress: session.terminalCommitInProgress,
            mcpFollowUpRunPending: session.mcpFollowUpRunPending,
            isComposerSubmissionInFlight: session.isComposerSubmissionInFlight,
            isPreparingInitialWorktree: session.isPreparingInitialWorktree,
            isChangingExecutionLocation: session.isChangingExecutionLocation,
            hasPendingInstructions: !session.pendingInstructions.isEmpty,
            hasPendingACPSteeringInstructions: !session.pendingACPSteeringInstructions.isEmpty,
            hasPendingClaudeSteeringInstructions: !session.pendingClaudeSteeringInstructions.isEmpty,
            hasPendingAutoWake: session.oversight.pendingAutoWake != nil,
            hasPendingSelfCompact: session.selfCompactState.blocksOverseerDelivery,
            stopInProgress: session.stopState.isStopping(binding: session.persistentSessionBindingIdentity),
            backgroundCompactionSettling: session.isSettlingACPBackgroundCompaction,
            isCandidateClosing: candidate.isClosing,
            subscriptionAccountReadOnly: session.subscriptionAccountBinding.blocksProviderOperations,
            providerSwitchUnconfirmed: AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session),
            providerHandoverNeedsReview: AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session)
        )
    }

    static func w25LatestVisibleAssistantPreview(for session: AgentTabSession) -> String? {
        session.latestPeerAssistantText.flatMap { text in
            let redacted = AgentSessionLinkTextRedactor
                .redact(text.trimmingCharacters(in: .whitespacesAndNewlines), homeDirectory: NSHomeDirectory())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return redacted.isEmpty ? nil : redacted
        }
    }
}
