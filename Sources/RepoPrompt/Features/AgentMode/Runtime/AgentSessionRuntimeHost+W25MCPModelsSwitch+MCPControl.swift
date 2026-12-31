import Combine
import Foundation
import MCP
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

/// Wave 2.5 host boundary for `AgentModeViewModel+MCPControlPlane` and
/// `AgentModeViewModel+MCPTargetAdmission`.
///
/// Annotated `@MainActor` today so W4 flips this file alongside `AgentSessionRuntimeHost`
/// to `@AgentSessionActor`.
extension AgentSessionRuntimeHost {
    // MARK: - MCP Control Plane

    func w25_teardownMCPControl(
        for session: AgentTabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool,
        deactivateLiveControlContext: Bool,
        publishDetachedControlChange: Bool,
        approvalStore: ApplyEditsApprovalStore,
        onPermissionReset: @escaping @MainActor @Sendable (UUID) async -> Void
    ) async {
        codexCoordinator.handleMCPControlReset(
            for: session,
            reason: "Codex queued follow-up was cancelled because MCP control was torn down."
        )
        var resetTabID: UUID?
        let context = AgentSessionComposerSubmitRuntime.detachMCPControlState(for: session) {
            if publishChanges { resetTabID = session.tabID }
        }
        if let resetTabID {
            await onPermissionReset(resetTabID)
        }
        if let context {
            if deactivateLiveControlContext {
                await scope.mcp.deactivateControlContext(
                    session: session,
                    expectedContext: context,
                    approvalStore: approvalStore,
                    cleanupRegistration: cleanupSessionStore,
                    publishChanges: publishDetachedControlChange
                )
            } else if cleanupSessionStore {
                await AgentRunSessionStore.cleanup(registration: context.registration)
            }
        }
    }

    func w25_teardownMCPControl(
        tabID: UUID,
        cleanupSessionStore: Bool,
        publishChanges: Bool,
        deactivateLiveControlContext: Bool,
        publishDetachedControlChange: Bool,
        approvalStore: ApplyEditsApprovalStore,
        onPermissionReset: @escaping @MainActor @Sendable (UUID) async -> Void
    ) async {
        guard let session = scope.sessions[tabID] else { return }
        await w25_teardownMCPControl(
            for: session,
            cleanupSessionStore: cleanupSessionStore,
            publishChanges: publishChanges,
            deactivateLiveControlContext: deactivateLiveControlContext,
            publishDetachedControlChange: publishDetachedControlChange,
            approvalStore: approvalStore,
            onPermissionReset: onPermissionReset
        )
    }

    func w25_publishMCPStateChange(for session: AgentTabSession) {
        scope.mcp.handleObservedMCPStateChange(for: session)
    }

    func w25_wakeCurrentMCPWaitersForSteeringRequest(
        for session: AgentTabSession,
        steeringMessage: String?,
        source: String,
        targetScope: AgentSessionRuntimeStore.Scope?
    ) async {
        let originalScope = targetScope ?? scope
        guard let snapshot = originalScope.mcp.mcpSnapshot(for: session),
              let context = session.mcpControlContext
        else {
            AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: missing snapshot/control context source=\(source) tab=\(session.tabID) runState=\(session.runState.rawValue)")
            return
        }
        let tabID = session.tabID
        let steeringOriginIdentity = w25_activeRunSteeringOriginIdentity(for: session)
        guard originalScope.mcp.mcpControlContextMatches(
            tabID: tabID,
            sessionID: snapshot.sessionID,
            activationID: context.activationID,
            registration: context.registration
        ) else {
            AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] skip fire wake: control context mismatch source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
            return
        }
        let originRunID = steeringOriginIdentity.flatMap {
            w25_validatedSteeringOriginRunID($0, session: session, in: originalScope)
        }
        AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] fire wake current waiters source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID) status=\(snapshot.status.rawValue)")
        await AgentRunSessionStore.wakeCurrentWaiters(
            snapshot,
            cursor: .init(registration: context.registration, epoch: context.currentEpoch),
            reason: .steeringRequested,
            steeringMessage: steeringMessage,
            steeringOriginRunID: originRunID
        )
        await Task.yield()
        AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] fire wake yielded source=\(source) sessionID=\(snapshot.sessionID) tab=\(tabID)")
    }

    func w25_mcpSnapshot(sessionID: UUID) -> AgentRunMCPSnapshot? {
        guard let session = scope.mcp.controlRead(sessionID: sessionID).session else { return nil }
        return scope.mcp.mcpReadSnapshot(for: session)
    }

    func w25_mcpSnapshot(registration: AgentRunSessionStore.Registration) -> AgentRunMCPSnapshot? {
        guard let cursor = scope.mcp.waitCursor(sessionID: registration.sessionID),
              cursor.registration == registration
        else { return nil }
        return w25_mcpSnapshot(cursor: cursor)
    }

    func w25_mcpSnapshot(cursor: AgentRunSessionStore.WaitCursor) -> AgentRunMCPSnapshot? {
        guard let session = scope.mcp.controlRead(sessionID: cursor.registration.sessionID, registration: cursor.registration).session,
              let context = session.mcpControlContext,
              context.registration == cursor.registration,
              context.currentEpoch == cursor.epoch
        else { return nil }
        return scope.mcp.mcpReadSnapshot(for: session)
    }

    func w25_hasLiveMCPSession(
        parsedUUID: UUID,
        workspaceMatchingTabIDs: Set<UUID>
    ) async -> Bool {
        guard let liveSession = scope.sessions.values.first(where: { $0.activeAgentSessionID == parsedUUID }) else {
            return false
        }
        return liveSession.mcpControlContext?.sessionID == parsedUUID
            || workspaceMatchingTabIDs.contains(liveSession.tabID)
    }

    enum W25WorkspaceTargetCheckResult {
        case admittedEarly
        case requiresLifecycleAdmission
    }

    func w25_checkCurrentMCPWorkspaceTarget(
        tabID: UUID,
        sessionID: UUID,
        creationHandle: AgentSessionCreationHandle?,
        allowMatchingControlledSession: Bool,
        workspaceOwnsTarget: Bool,
        isCreationCurrent: @Sendable (AgentSessionCreationHandle) -> Bool
    ) throws -> W25WorkspaceTargetCheckResult {
        guard let session = scope.sessions[tabID],
              session.activeAgentSessionID == sessionID
        else {
            throw MCPError.invalidParams(
                "The active workspace or Agent session target changed before the operation completed."
            )
        }
        if let handle = creationHandle {
            guard handle.session === session, isCreationCurrent(handle) else {
                throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
            }
        } else if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        if allowMatchingControlledSession,
           session.mcpControlContext?.sessionID == sessionID
        {
            return .admittedEarly
        }
        guard workspaceOwnsTarget else {
            throw MCPError.invalidParams(
                "The Agent session target is no longer owned by the expected workspace."
            )
        }
        return .requiresLifecycleAdmission
    }

    func w25_validateAgentRunSpawnAllowed(
        sourceTabID: UUID?,
        isExploreOnly: Bool
    ) throws {
        guard let sourceTabID, let sourceSession = scope.sessions[sourceTabID] else { return }
        if let message = sourceSession.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        guard let controlContext = sourceSession.mcpControlContext else { return }
        if isExploreOnly, controlContext.taskLabelKind == .explore {
            throw MCPError.invalidParams("Explore agents cannot start additional explore agents.")
        }
        guard sourceSession.parentSessionID != nil else { return }
        if isExploreOnly { return }
        throw MCPError.invalidParams(
            "Sub-agents cannot start additional agent runs. Only top-level MCP-started agent sessions may spawn sub-agents; sub-agents with an engineer, pair, or design task role may start read-only explore children with agent_explore."
        )
    }

    func w25_mcpSpawnParentSessionID(sourceTabID: UUID?) -> UUID? {
        guard let sourceTabID, let sourceSession = scope.sessions[sourceTabID],
              sourceSession.qualifiedRestorationReadiness.isAuthoritative,
              sourceSession.operationAdmissionFailureMessage == nil
        else { return nil }
        return sourceSession.activeAgentSessionID
    }

    func w25_mcpReconcileRoutedSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedParentSessionID: UUID,
        targetTabID: UUID,
        targetSessionID: UUID?,
        didCommit: @MainActor @Sendable (AgentTabSession, AgentSessionWorktreeRuntime.WorktreeBindingsChange) -> Void
    ) async throws -> [AgentSessionWorktreeBinding] {
        guard let sourceSession = scope.sessions[sourceTabID] else {
            throw MCPError.invalidParams(
                "agent_run.start could not find the routed source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.activeAgentSessionID == expectedParentSessionID else {
            throw MCPError.invalidParams(
                "agent_run.start routed source Agent session identity changed before worktree inheritance."
            )
        }
        let expectedBindings = sourceSession.worktreeBindings
        if !expectedBindings.isEmpty,
           let controlContext = sourceSession.mcpControlContext
        {
            guard controlContext.sessionID == expectedParentSessionID else {
                throw MCPError.invalidParams(
                    "agent_run.start routed source MCP control context changed before worktree inheritance."
                )
            }
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the routed source Agent session is hydrated."
            )
        }
        guard let targetSessionID,
              let targetSession = scope.sessions[targetTabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the routed child Agent session for worktree inheritance."
            )
        }
        if targetSession.worktreeBindings.isEmpty {
            if let committed = scope.worktrees.commitBindings(expectedBindings, to: targetSession) {
                await didCommit(targetSession, committed.change)
            }
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings conflict with the routed source session."
            )
        }
        return expectedBindings
    }

    func w25_mcpRequireRoutedSpawnWorktreeBindings(
        _ expectedBindings: [AgentSessionWorktreeBinding],
        expectedParentSessionID: UUID,
        targetTabID: UUID,
        targetSessionID: UUID?
    ) throws {
        guard let targetSessionID,
              let targetSession = scope.sessions[targetTabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == expectedParentSessionID,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start child worktree bindings changed before provider startup."
            )
        }
    }

    func w25_mcpReconcileExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        targetTabID: UUID,
        targetSessionID: UUID?,
        didCommit: @MainActor @Sendable (AgentTabSession, AgentSessionWorktreeRuntime.WorktreeBindingsChange) -> Void
    ) async throws {
        guard let sourceSession = scope.sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the explicit-tab source Agent session for worktree inheritance."
            )
        }
        guard sourceSession.hasLoadedPersistedState else {
            throw MCPError.invalidParams(
                "agent_run.start cannot inherit worktree bindings before the explicit-tab source Agent session is hydrated."
            )
        }
        guard sourceSession.worktreeBindings == expectedBindings else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source worktree bindings changed after launch capture."
            )
        }
        guard let targetSessionID,
              let targetSession = scope.sessions[targetTabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil
        else {
            throw MCPError.invalidParams(
                "agent_run.start could not validate the top-level target Agent session for explicit-tab worktree inheritance."
            )
        }
        if targetSession.worktreeBindings.isEmpty {
            if let committed = scope.worktrees.commitBindings(expectedBindings, to: targetSession) {
                await didCommit(targetSession, committed.change)
            }
        } else if targetSession.worktreeBindings != expectedBindings {
            throw MCPError.invalidParams(
                "agent_run.start target worktree bindings conflict with the explicit-tab source session."
            )
        }
    }

    func w25_mcpRequireExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        targetTabID: UUID,
        targetSessionID: UUID?
    ) throws {
        guard let sourceSession = scope.sessions[sourceTabID],
              sourceSession.activeAgentSessionID == expectedSourceSessionID,
              sourceSession.hasLoadedPersistedState,
              sourceSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start explicit-tab source Agent session or worktree bindings changed before provider startup."
            )
        }
        guard let targetSessionID,
              let targetSession = scope.sessions[targetTabID],
              targetSession.activeAgentSessionID == targetSessionID,
              targetSession.parentSessionID == nil,
              targetSession.worktreeBindings == expectedBindings
        else {
            throw MCPError.invalidParams(
                "agent_run.start top-level target worktree bindings changed before provider startup."
            )
        }
    }

    struct W25SpawnParentIndexSnapshot {
        let lastUserMessageAt: Date?
        let lastActivityAt: Date
        let lastRunStateRaw: String
        let itemCount: Int
        let agentKindRaw: String
        let agentModelRaw: String
        let persistedReasoningEffortRaw: String?
        let autoEditEnabled: Bool
        let autoWakeOnUpdates: Bool
        let autoWakeTargetSessionIDs: Set<UUID>
        let routineWakeIntervalEnabled: Bool
        let routineWakeIntervalSeconds: Int
        let periodicIdleWakeEnabled: Bool
        let periodicIdleWakeIntervalSeconds: Int
        let isMCPOriginated: Bool
    }

    struct W25ApplySpawnParentOutcome {
        let sessionID: UUID
        let effectiveParentSessionID: UUID
        let assignedParent: Bool
        let didCopyParentWorktreeBindings: Bool
        let didRefreshMCPPermissionProfile: Bool
        let taskLabelRaw: String?
        let originatingConnectionID: UUID?
        let indexSnapshot: W25SpawnParentIndexSnapshot
    }

    func w25_applySpawnParentSessionID(
        _ parentSessionID: UUID,
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        authoritativeParentTabID: UUID?,
        inheritWorktreeBindings: Bool
    ) async -> W25ApplySpawnParentOutcome? {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID,
              let sessionID = session.activeAgentSessionID
        else { return nil }
        let assignedParent: Bool
        let effectiveParentSessionID: UUID
        if let existingParentSessionID = session.parentSessionID {
            effectiveParentSessionID = existingParentSessionID
            assignedParent = false
        } else {
            guard sessionID != parentSessionID else { return nil }
            AgentSessionComposerSubmitRuntime.assignSpawnParent(parentSessionID, to: session)
            effectiveParentSessionID = parentSessionID
            assignedParent = true
        }
        guard sessionID != effectiveParentSessionID else { return nil }

        let indexSnapshot = W25SpawnParentIndexSnapshot(
            lastUserMessageAt: session.lastUserMessageAt,
            lastActivityAt: session.lastActivityAt,
            lastRunStateRaw: session.runState.rawValue,
            itemCount: max(session.transcriptCanonicalVisibleRowCount, session.items.count),
            agentKindRaw: session.selectedAgent.rawValue,
            agentModelRaw: session.selectedModelRaw,
            persistedReasoningEffortRaw: session.persistedReasoningEffortRaw,
            autoEditEnabled: session.autoEditEnabled,
            autoWakeOnUpdates: session.oversight.autoWakeOnUpdates,
            autoWakeTargetSessionIDs: session.oversight.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: session.oversight.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: session.oversight.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: session.oversight.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: session.oversight.periodicIdleWakeIntervalSeconds,
            isMCPOriginated: session.isMCPOriginated
        )

        var didCopyParentWorktreeBindings = false
        if assignedParent,
           inheritWorktreeBindings,
           session.worktreeBindings.isEmpty,
           let parentTabID = authoritativeParentTabID,
           let parentSession = scope.sessions[parentTabID],
           parentSession.activeAgentSessionID == effectiveParentSessionID,
           !parentSession.worktreeBindings.isEmpty
        {
            AgentSessionComposerSubmitRuntime.inheritWorktreeBindings(from: parentSession, to: session)
            didCopyParentWorktreeBindings = true
        }

        var didRefreshMCPPermissionProfile = false
        if assignedParent, session.mcpControlContext != nil {
            let nextProfile = providerBindingService.permissionProfileForMCPActivation(
                isSubagent: w25_usesSubagentPermissionPolicy(for: session),
                provider: session.selectedAgent.providerBindingID
            )
            didRefreshMCPPermissionProfile = AgentSessionComposerSubmitRuntime.refreshMCPPermissionProfile(
                nextProfile,
                for: session
            )
        }

        if assignedParent || didCopyParentWorktreeBindings || didRefreshMCPPermissionProfile {
            scope.persistence.scheduleSave(for: tabID)
        }

        return W25ApplySpawnParentOutcome(
            sessionID: sessionID,
            effectiveParentSessionID: effectiveParentSessionID,
            assignedParent: assignedParent,
            didCopyParentWorktreeBindings: didCopyParentWorktreeBindings,
            didRefreshMCPPermissionProfile: didRefreshMCPPermissionProfile,
            taskLabelRaw: session.mcpControlContext?.taskLabelKind?.rawValue,
            originatingConnectionID: session.mcpControlContext?.originatingConnectionID,
            indexSnapshot: indexSnapshot
        )
    }

    struct W25MCPConfigureSessionOutcome {
        let permissionProfileChanged: Bool
        let parametersChanged: Bool
    }

    func w25_mcpConfigureSession(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        modelParameterSelections: [ACPModelParameterSelection],
        requireInactiveRunState: Bool,
        creationHandle: AgentSessionCreationHandle?,
        normalizeSelection: @escaping @MainActor @Sendable (String, String) async -> AgentModelCatalog.NormalizedAgentSelection,
        beforeCommit: (@MainActor () async -> Void)?,
        requireMainActorAuthority: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws -> W25MCPConfigureSessionOutcome {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else {
            throw MCPError.invalidParams("The Agent session changed during model configuration.")
        }
        let expectedSessionID = session.activeAgentSessionID
        let configurationBindingToken = session.currentRestorationBindingToken

        func requireRuntimeAdmission() throws {
            guard scope.sessions[tabID] === session,
                  session.currentRestorationBindingToken == configurationBindingToken
            else {
                throw MCPError.invalidParams("The Agent session changed during model configuration.")
            }
            if let creationHandle {
                guard creationHandle.session === session, session.creationHandleIsCurrent(creationHandle) else {
                    throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
                }
            } else if let message = session.operationAdmissionFailureMessage {
                throw MCPError.invalidParams(message)
            }
            guard requireInactiveRunState || !modelParameterSelections.isEmpty else { return }
            guard scope.sessions[tabID] === session,
                  session.activeAgentSessionID == expectedSessionID,
                  !session.bindingTransitionInProgress
            else {
                throw MCPError.invalidParams("The agent session binding changed before model configuration.")
            }
            guard !session.runState.isActive else {
                throw MCPError.invalidParams("Cannot change model settings while this session is actively running.")
            }
        }

        try await requireMainActorAuthority()
        try requireRuntimeAdmission()
        let selectedAgentRaw = agentRaw ?? session.selectedAgent.rawValue
        let selectedModelRaw = modelRaw ?? session.selectedModelRaw
        let normalized = await normalizeSelection(selectedAgentRaw, selectedModelRaw)
        try await requireMainActorAuthority()
        try requireRuntimeAdmission()

        let previousPermissionProfile = session.permissionProfile
        let previousParameters = session.acpModelParameterSelections
        var mainActorAuthorityError: Error?

        try await configureMCPModel(
            for: session,
            selection: normalized,
            reasoningEffortRaw: reasoningEffortRaw,
            parameters: modelParameterSelections,
            beforeCommit: {
                if let beforeCommit {
                    await beforeCommit()
                }
                do {
                    try await requireMainActorAuthority()
                    mainActorAuthorityError = nil
                } catch {
                    mainActorAuthorityError = error
                }
            },
            requireAdmission: {
                if let mainActorAuthorityError {
                    throw mainActorAuthorityError
                }
                try requireRuntimeAdmission()
            }
        )

        let permissionProfileChanged = session.permissionProfile != previousPermissionProfile
        let parametersChanged = session.acpModelParameterSelections != previousParameters
        if session.activeAgentSessionID != nil {
            scope.persistence.scheduleSave(for: tabID)
        }
        scope.mcp.handleObservedMCPStateChange(for: session)
        return W25MCPConfigureSessionOutcome(
            permissionProfileChanged: permissionProfileChanged,
            parametersChanged: parametersChanged
        )
    }

    func w25_usesSubagentPermissionPolicy(tabID: UUID, expectedSessionObjectID: ObjectIdentifier) -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        return w25_usesSubagentPermissionPolicy(for: session)
    }

    func w25_usesSubagentPermissionPolicy(for session: AgentTabSession) -> Bool {
        session.parentSessionID != nil || session.mcpControlContext != nil || session.isMCPOriginated
    }

    func w25_stageAgentRunOracleReviewSource(
        _ source: AgentRunOracleReviewSource,
        targetTabID: UUID,
        targetSessionID: UUID,
        targetWorkspaceID: UUID,
        expectedParentSessionID: UUID?
    ) throws {
        guard let session = scope.sessions[targetTabID],
              session.activeAgentSessionID == targetSessionID,
              session.mcpControlContext?.sessionID == targetSessionID
        else {
            throw AgentRunOracleReviewUnavailableReason.targetActivationMismatch
        }
        try scope.mcp.stageAgentRunOracleReviewSource(
            source,
            session: session,
            sessionID: targetSessionID,
            workspaceID: targetWorkspaceID,
            expectedParentSessionID: expectedParentSessionID
        )
    }

    func w25_mcpDelegatedAgentRunOracleReviewContext(
        tabID: UUID,
        workspaceID: UUID,
        sessionID: UUID,
        runID: UUID
    ) throws -> DelegatedAgentRunOracleReviewContext? {
        try scope.mcp.mcpDelegatedAgentRunOracleReviewContext(
            tabID: tabID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            runID: runID
        )
    }

    func w25_mcpHasAgentRunOracleReviewContextExpectation(tabID: UUID) -> Bool {
        scope.mcp.mcpHasAgentRunOracleReviewContextExpectation(tabID: tabID)
    }

    func w25_mcpActivateControlContext(
        forTabID tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        sessionID: UUID,
        originatingConnectionID: UUID?,
        taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        startPending: Bool,
        markSessionAsMCPOriginated: Bool,
        requireInactiveRunState: Bool,
        creationHandle: AgentSessionCreationHandle?,
        initialResidentEndpoint: DomainAgentSessionLinkEndpointIdentity?,
        approvalStore: ApplyEditsApprovalStore,
        approvalScope: ApplyEditsApprovalScope,
        perfRecorder: any AgentModePerfRecording,
        preflightLateResidentTarget: @escaping @MainActor @Sendable () async throws -> DomainAgentSessionLinkEndpointIdentity?,
        validateMainActorOwner: @escaping @MainActor @Sendable (AgentSessionMCPRuntime.ControlActivationOwnership) async throws -> Void,
        deactivateExistingSession: @escaping @MainActor @Sendable (UUID) async -> Void
    ) async throws -> AgentMCPControlContext {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        try await validateMainActorOwner(.resident)
        guard let activationCommand = try w25_runtimeCommand(
            sessionID: sessionID,
            requirement: creationHandle.map { .creation($0) } ?? .restored
        ), activationCommand.writer.session === session else {
            throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
        }
        let activationWriter = activationCommand.writer
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session is already running and cannot be reactivated for inactive MCP control."
            )
        }
        var residentEndpoint = initialResidentEndpoint
        if creationHandle == nil, residentEndpoint == nil, AgentSessionMCPRuntime.isMCPResidentAppOwned(session) {
            residentEndpoint = try await preflightLateResidentTarget()
            guard residentEndpoint != nil else {
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
            }
        }
        let activationBindingToken = session.currentRestorationBindingToken
        let resolvedResidentEndpoint = residentEndpoint

        func requireRuntimeActivationOwner(
            ownership: AgentSessionMCPRuntime.ControlActivationOwnership = .resident
        ) throws {
            guard activationCommand.isCurrent else {
                throw MCPError.invalidParams("The requested agent session writer changed during MCP control activation.")
            }
            guard scope.sessions[tabID] === session,
                  session.currentRestorationBindingToken == activationBindingToken
            else {
                throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
            }
            try scope.administration.requireSessionConfigurationAdmission(
                session,
                creationHandle: creationHandle,
                requireCurrentCreation: { handle in
                    guard handle.session === session, session.creationHandleIsCurrent(handle) else {
                        throw AgentModeViewModel.PersistentBindingMutationError.staleTransition
                    }
                },
                admitCommand: { id, requirement in
                    try self.w25_runtimeCommand(sessionID: id, requirement: requirement)
                }
            )
            if creationHandle == nil {
                if let endpoint = resolvedResidentEndpoint {
                    if let failure = session.restorationAdmissionFailureMessage {
                        throw MCPError.invalidParams(failure)
                    }
                    guard endpoint.windowID == routeID,
                          ownership.matches(session),
                          session.permitsBoundOperationAndSave,
                          !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: endpoint.sessionID),
                          !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: endpoint.sessionID),
                          scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID) == endpoint
                    else {
                        throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
                    }
                    try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(session)
                    try scope.linkExecution?.mcpRequireResidentLinkFence(endpoint, authoritativeHasLinks: false)
                } else if case .installed = ownership {
                    guard ownership.matches(session) else {
                        throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
                    }
                } else if AgentSessionMCPRuntime.isMCPResidentAppOwned(session) {
                    throw MCPError.invalidParams(AgentModeViewModel.mcpResidentTargetError)
                }
            }
        }

        try requireRuntimeActivationOwner()
        try await validateMainActorOwner(.resident)
        scope.mcp.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        let existingContext = session.mcpControlContext
        let activationID = UUID()
        if existingContext != nil {
            codexCoordinator.handleMCPControlReset(
                for: session,
                reason: "Codex queued follow-up was cancelled because MCP control was replaced."
            )
        }
        if let existingSessionID = existingContext?.sessionID,
           existingSessionID != sessionID
        {
            await deactivateExistingSession(existingSessionID)
        }
        try requireRuntimeActivationOwner()
        try await validateMainActorOwner(.resident)
        let controlGenerationBeforeRetirement = session.mcpControlActivationGeneration
        await codexCoordinator.awaitCodexComputerUseRetirement(for: session.tabID)
        guard scope.sessions[tabID] === session,
              session.activeAgentSessionID == sessionID,
              !session.bindingTransitionInProgress,
              session.mcpControlActivationGeneration == controlGenerationBeforeRetirement
        else {
            throw MCPError.invalidParams("The requested agent session binding changed before MCP control activation.")
        }
        if requireInactiveRunState, session.runState.isActive {
            throw MCPError.invalidParams(
                "The requested agent session became active before MCP control activation."
            )
        }
        try requireRuntimeActivationOwner()
        try await validateMainActorOwner(.resident)
        return try await activationWriter.scope.mcp.activateControlContext(
            command: activationCommand,
            activationID: activationID,
            originatingConnectionID: originatingConnectionID,
            taskLabelKind: taskLabelKind,
            startPending: startPending,
            markSessionAsMCPOriginated: markSessionAsMCPOriginated,
            requireInactiveRunState: requireInactiveRunState,
            resources: .init(
                approvalStore: approvalStore,
                approvalScope: approvalScope,
                providerBindings: providerBindingService,
                perfRecorder: perfRecorder
            ),
            revalidateAdmission: { ownership in
                try requireRuntimeActivationOwner(ownership: ownership)
            }
        )
    }

    func w25_mcpDeactivateControlContext(
        sessionID: UUID,
        cleanupSessionStore: Bool,
        approvalStore: ApplyEditsApprovalStore
    ) async {
        scope.mcp.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        guard let session = scope.mcp.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID
        else { return }
        await scope.mcp.deactivateControlContext(
            session: session,
            expectedContext: context,
            approvalStore: approvalStore,
            cleanupRegistration: cleanupSessionStore
        )
    }

    func w25_mcpDeactivateOwnedControlContext(
        sessionID: UUID,
        expectedContext: AgentMCPControlContext,
        approvalStore: ApplyEditsApprovalStore
    ) async -> Bool {
        guard let session = scope.mcp.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.writerIdentity == expectedContext.writerIdentity,
              context.activationID == expectedContext.activationID,
              context.registration == expectedContext.registration,
              !session.runState.isActive
        else { return false }
        return await scope.mcp.deactivateControlContext(
            session: session,
            expectedContext: context,
            approvalStore: approvalStore,
            cleanupRegistration: true,
            requireInactive: true
        )
    }

    func w25_mcpControlContextMatchesForCleanup(
        sessionID: UUID,
        activationID: UUID,
        registration: AgentRunSessionStore.Registration
    ) async -> Bool {
        guard let session = scope.mcp.controlSessionForTeardown(sessionID: sessionID),
              let context = session.mcpControlContext,
              context.sessionID == sessionID,
              context.activationID == activationID,
              context.registration == registration
        else { return false }
        return true
    }

    func w25_activeRunSteeringOriginIdentity(
        for session: AgentTabSession
    ) -> AgentModeViewModel.ActiveRunSteeringOriginIdentity? {
        guard let runID = session.runID else { return nil }
        return AgentModeViewModel.ActiveRunSteeringOriginIdentity(
            tabID: session.tabID,
            runID: runID,
            runAttemptID: session.activeRunAttemptID
        )
    }

    func w25_validatedSteeringOriginRunID(
        _ identity: AgentModeViewModel.ActiveRunSteeringOriginIdentity,
        session: AgentTabSession,
        in targetScope: AgentSessionRuntimeStore.Scope? = nil
    ) -> UUID? {
        let resolvedScope = targetScope ?? scope
        guard resolvedScope.sessions[identity.tabID] === session,
              session.runState.isActive,
              session.runID == identity.runID,
              session.activeRunAttemptID == identity.runAttemptID
        else { return nil }
        return identity.runID
    }

    struct W25MCPActiveDispatchWakeIdentity: Equatable {
        let tabID: UUID
        let sessionID: UUID
        let activationID: UUID
        let registration: AgentRunSessionStore.Registration
        let runID: UUID?
        let runAttemptID: UUID?
        let codexControllerInstanceID: ObjectIdentifier?
        let codexControllerGeneration: UUID?
        let claudeControllerInstanceID: ObjectIdentifier?
        let acpControllerInstanceID: ObjectIdentifier?
    }

    private func w25_mcpActiveDispatchWakeIdentity(
        for session: AgentTabSession,
        sessionID: UUID
    ) -> W25MCPActiveDispatchWakeIdentity? {
        guard let context = session.mcpControlContext,
              context.sessionID == sessionID
        else { return nil }
        return W25MCPActiveDispatchWakeIdentity(
            tabID: session.tabID,
            sessionID: sessionID,
            activationID: context.activationID,
            registration: context.registration,
            runID: session.runID,
            runAttemptID: session.activeRunAttemptID,
            codexControllerInstanceID: session.codexController.map(ObjectIdentifier.init),
            codexControllerGeneration: session.codexControllerGeneration,
            claudeControllerInstanceID: session.claudeController.map(ObjectIdentifier.init),
            acpControllerInstanceID: session.acpController.map(ObjectIdentifier.init)
        )
    }

    func w25_mcpActiveDispatchWakeIdentityMatches(
        _ identity: W25MCPActiveDispatchWakeIdentity,
        session: AgentTabSession,
        in targetScope: AgentSessionRuntimeStore.Scope
    ) -> Bool {
        guard targetScope.sessions[identity.tabID] === session,
              session.runState.isActive,
              let context = session.mcpControlContext
        else { return false }
        return context.sessionID == identity.sessionID
            && context.activationID == identity.activationID
            && context.registration == identity.registration
            && session.runID == identity.runID
            && session.activeRunAttemptID == identity.runAttemptID
            && session.codexController.map(ObjectIdentifier.init) == identity.codexControllerInstanceID
            && session.codexControllerGeneration == identity.codexControllerGeneration
            && session.claudeController.map(ObjectIdentifier.init) == identity.claudeControllerInstanceID
            && session.acpController.map(ObjectIdentifier.init) == identity.acpControllerInstanceID
    }

    private func w25_mcpActiveInstructionDispatchPlan(
        for session: AgentTabSession
    ) -> AgentMCPActiveInstructionDispatchPlan {
        switch scope.linkExecution?.inputRouting(for: session, hasImages: false).activeSteering {
        case .claudeNativeInterrupt:
            return AgentMCPActiveInstructionDispatchPlan(
                delivery: .queuedClaudeInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case .acpPrompt:
            return AgentMCPActiveInstructionDispatchPlan(
                delivery: .queuedACPInterrupt,
                codexAttemptID: nil,
                signalsDeliveryAfterDispatch: false
            )
        case nil:
            break
        }
        if session.selectedAgent == .codexExec {
            return AgentMCPActiveInstructionDispatchPlan(
                delivery: .dispatchedCodexTurn,
                codexAttemptID: AgentSessionComposerSubmitRuntime.beginCodexInput(for: session),
                signalsDeliveryAfterDispatch: true
            )
        }
        return AgentMCPActiveInstructionDispatchPlan(
            delivery: .queuedFollowUp,
            codexAttemptID: nil,
            signalsDeliveryAfterDispatch: true
        )
    }

    private func w25_awaitCodexSteerAck(
        session: AgentTabSession,
        attemptID: UUID
    ) async throws -> AgentMCPInstructionDispatch {
        let state = await AgentSessionComposerSubmitRuntime.awaitCodexInputResult(attemptID, for: session)
        switch state {
        case .durablyQueued:
            return .queuedFollowUp
        case .steerAccepted, .startAccepted, .controlAccepted:
            return .dispatchedCodexTurn
        case .cancelled:
            if Task.isCancelled {
                throw CancellationError()
            }
            throw MCPError.invalidParams(
                state.failureDescriptionForMCP ?? "Codex steer was cancelled before it reached the active run."
            )
        case .failed, .stale, .timedOut:
            throw MCPError.internalError(
                state.failureDescriptionForMCP ?? "Codex steer was not confirmed by the provider."
            )
        }
    }

    private func w25_wakeCurrentMCPWaitersForSteeringRequestInternal(
        for session: AgentTabSession,
        steeringMessage: String?,
        steeringOriginRunID: UUID?,
        mcp: AgentSessionMCPRuntime
    ) async {
        guard let (snapshot, context) = mcp.currentSteeringSnapshot(for: session, operation: "wake") else { return }
        AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] waking current agent_run waiters reason=steering_requested sessionID=\(snapshot.sessionID) tab=\(session.tabID) status=\(snapshot.status.rawValue) runState=\(session.runState.rawValue)")
        await AgentRunSessionStore.wakeCurrentWaiters(
            snapshot,
            cursor: .init(registration: context.registration, epoch: context.currentEpoch),
            reason: .steeringRequested,
            steeringMessage: steeringMessage,
            steeringOriginRunID: steeringOriginRunID
        )
    }

    private func w25_wakeMCPWaitersForActiveDispatch(
        delivery: AgentMCPInstructionDispatch,
        session: AgentTabSession,
        sessionID: UUID,
        steeringMessage: String,
        expectedIdentity: W25MCPActiveDispatchWakeIdentity?,
        targetScope: AgentSessionRuntimeStore.Scope,
        toolExecutionRuntime: MCPToolExecutionRuntime?
    ) async -> Bool {
        guard delivery.isActiveRunDispatch else { return false }
        let runIDToWake = expectedIdentity?.runID ?? session.runID
        if let runID = runIDToWake,
           let toolExecutionRuntime
        {
            await toolExecutionRuntime.wakeAgentRunWaitersOwnedByActiveRun(
                runID: runID,
                source: "mcp-dispatch-parent-run",
                steeringMessage: steeringMessage,
                steeringOriginRunID: { [weak self, weak session] in
                    guard let self,
                          let session,
                          let expectedIdentity,
                          w25_mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: targetScope)
                    else { return nil }
                    return expectedIdentity.runID
                },
                publicationForSessionID: { [publication = targetScope.mcp] childSessionID in
                    publication.waitPublication(sessionID: childSessionID)
                }
            )
        }
        if let expectedIdentity,
           !w25_mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: targetScope)
        {
            AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] skip current wake: active dispatch identity changed after parent wake sessionID=\(sessionID)")
            return false
        }
        await w25_wakeCurrentMCPWaitersForSteeringRequestInternal(
            for: session,
            steeringMessage: steeringMessage,
            steeringOriginRunID: expectedIdentity?.runID,
            mcp: targetScope.mcp
        )
        await Task.yield()
        AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch yielded after steering wake sessionID=\(sessionID)")
        return true
    }

    private func w25_signalMCPInstructionDeliveredIfIdentityMatches(
        for session: AgentTabSession,
        expectedIdentity: W25MCPActiveDispatchWakeIdentity?,
        targetScope: AgentSessionRuntimeStore.Scope
    ) async -> Bool {
        if let expectedIdentity,
           !w25_mcpActiveDispatchWakeIdentityMatches(expectedIdentity, session: session, in: targetScope)
        {
            AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] skip instruction-delivered signal: active dispatch identity changed sessionID=\(expectedIdentity.sessionID)")
            return false
        }
        await targetScope.mcp.signalMCPInstructionDelivered(for: session)
        return true
    }

    private func w25_startQueuedProviderSteeringForMCPDispatch(
        delivery: AgentMCPInstructionDispatch,
        session: AgentTabSession,
        targetScope: AgentSessionRuntimeStore.Scope,
        ensureRunService: @escaping @MainActor @Sendable () async -> Void
    ) async throws {
        if targetScope.execution == nil, targetScope === scope {
            await ensureRunService()
        }
        let execution = targetScope.execution
        switch delivery {
        case .queuedClaudeInterrupt:
            guard let execution,
                  await execution.submitQueuedClaudeSteeringIfSupported(session: session)
            else {
                throw MCPError.internalError(
                    "Claude steer could not be queued because the run is no longer ready for interruption."
                )
            }
        case .queuedACPInterrupt:
            guard let execution,
                  await execution.submitQueuedACPSteeringIfSupported(session: session)
            else {
                throw MCPError.internalError(
                    "ACP steer could not be queued because the run is no longer ready for interruption."
                )
            }
        default:
            break
        }
    }

    private func w25_cancelCodexSteerAck(
        tabID: UUID,
        sessionObjectID: ObjectIdentifier,
        attemptID: UUID
    ) async {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == sessionObjectID
        else { return }
        session.codexSteerAckTracker.cancel(attemptID: attemptID)
    }

    func w25_mcpDispatchInstruction(
        sessionID: UUID,
        text: String,
        allowStartingRun: Bool,
        workflow: AgentWorkflowDefinition?,
        hasRemoteAttachments: Bool,
        remoteInterviewFirst: Bool?,
        toolExecutionRuntime: MCPToolExecutionRuntime?,
        isHostCurrent: @escaping @MainActor @Sendable () async -> Bool,
        validateInitialStart: (@MainActor () async throws -> Void)?,
        ensureRunService: @escaping @MainActor @Sendable () async -> Void,
        submitTurn: @escaping @MainActor (UUID, String, UUID?, W25MCPActiveDispatchWakeIdentity?) async -> (AgentModeViewModel.UserTurnSubmissionResult, Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?)
    ) async throws -> AgentMCPInstructionDispatch {
        guard let originalWriter = scope.mcp.controlledWriter(sessionID: sessionID),
              originalWriter.ownsPersistentClaim, !originalWriter.scope.isRetiring
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        let originalScope = originalWriter.scope
        let session = originalWriter.session
        let tabID = session.tabID
        let sessionObjectID = ObjectIdentifier(session)

        func isOriginalDispatchWriterCurrent() async -> Bool {
            guard await isHostCurrent() else { return false }
            return originalScope === scope
                && originalScope.sessions[tabID] === session
                && originalWriter.ownsPersistentClaim
                && !originalScope.isRetiring
                && originalScope.mcp.controlledWriter(sessionID: sessionID)?.identity == originalWriter.identity
        }
        func requireOriginalDispatchWriter() async throws {
            guard await isOriginalDispatchWriterCurrent() else {
                throw MCPError.invalidParams("The session changed. Retry the turn.")
            }
        }

        if let message = session.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
        try await validateInitialStart?()
        try await requireOriginalDispatchWriter()
        let dispatchBindingToken = session.currentRestorationBindingToken
        try Task.checkCancellation()
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty || hasRemoteAttachments else {
            throw MCPError.invalidParams("message is required.")
        }
        if let interaction = originalScope.mcp.mcpPendingInteraction(for: session),
           interaction.kind != .instruction
        {
            throw MCPError.invalidParams(
                "The run is waiting on \(interaction.kind.rawValue). Use agent_run.respond instead."
            )
        }

        var delivery: AgentMCPInstructionDispatch
        let codexAttemptID: UUID?
        let signalsDeliveryAfterDispatch: Bool
        if session.runState == .waitingForUser, session.instructionContinuation != nil {
            delivery = .deliveredIntoWaitingContinuation
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        } else if session.runState.isActive {
            let plan = w25_mcpActiveInstructionDispatchPlan(for: session)
            delivery = plan.delivery
            codexAttemptID = plan.codexAttemptID
            signalsDeliveryAfterDispatch = plan.signalsDeliveryAfterDispatch
        } else {
            guard allowStartingRun else {
                throw MCPError.invalidParams("The run is not active. Use agent_run.start to begin a new run.")
            }
            delivery = .startedRun
            codexAttemptID = nil
            signalsDeliveryAfterDispatch = false
        }
        if hasRemoteAttachments, delivery != .startedRun {
            throw MCPError.invalidParams("Wait for the current run to finish before sending attachments.")
        }
        if remoteInterviewFirst == true, delivery != .startedRun {
            throw MCPError.invalidParams("Interview first is only available when starting a new chat.")
        }

        // The run this input was meant for, including a reply to a waiting turn.
        let steeredRun = delivery == .startedRun ? nil : w25_mcpActiveDispatchWakeIdentity(for: session, sessionID: sessionID)
        let activeDispatchWakeIdentity = delivery.isActiveRunDispatch ? steeredRun : nil

        return try await withTaskCancellationHandler {
            defer {
                if Task.isCancelled, let codexAttemptID {
                    AgentSessionComposerSubmitRuntime.cancelCodexInput(codexAttemptID, for: session)
                }
            }

            try Task.checkCancellation()
            guard await isOriginalDispatchWriterCurrent(),
                  session.currentRestorationBindingToken == dispatchBindingToken
            else {
                if let codexAttemptID {
                    AgentSessionComposerSubmitRuntime.cancelCodexInput(codexAttemptID, for: session)
                }
                throw MCPError.invalidParams("The session changed. Retry the turn.")
            }
            var submission: AgentModeViewModel.UserTurnSubmissionResult
            var pendingSwitchSubmission: Task<AgentModeViewModel.UserTurnSubmissionResult, Never>?
            AgentSessionComposerSubmitRuntime.beginMCPInstructionDispatch(for: session)
            defer {
                AgentSessionComposerSubmitRuntime.finishMCPInstructionDispatch(for: session)
            }
            let previousSessionWorkflow = session.selectedWorkflow
            session.selectedWorkflow = workflow
            let submitOutcome = await submitTurn(tabID, trimmedText, codexAttemptID, steeredRun)
            session.selectedWorkflow = previousSessionWorkflow
            submission = submitOutcome.0
            pendingSwitchSubmission = submitOutcome.1
            if let pendingSwitchSubmission {
                submission = await withTaskCancellationHandler {
                    await pendingSwitchSubmission.value
                } onCancel: {
                    pendingSwitchSubmission.cancel()
                }
            }
            switch submission {
            case .submitted:
                AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] mcpDispatch submitted sessionID=\(sessionID) delivery=\(delivery.rawValue) runState=\(session.runState.rawValue) isActiveDispatch=\(delivery.isActiveRunDispatch) runID=\(String(describing: session.runID))")
                if let codexAttemptID {
                    try await w25_startQueuedProviderSteeringForMCPDispatch(
                        delivery: delivery,
                        session: session,
                        targetScope: originalScope,
                        ensureRunService: ensureRunService
                    )
                    AgentSessionComposerSubmitRuntime.authorizeCodexInput(codexAttemptID, for: session)
                    delivery = try await w25_awaitCodexSteerAck(session: session, attemptID: codexAttemptID)
                    let didWake: Bool
                    if let activeDispatchWakeIdentity {
                        didWake = await w25_wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            targetScope: originalScope,
                            toolExecutionRuntime: toolExecutionRuntime
                        )
                    } else {
                        AgentModeViewModel.steeringDebugLog("[AgentRunSteeringWake] skip wake: active Codex dispatch had no captured identity sessionID=\(sessionID)")
                        didWake = false
                    }
                    if didWake, delivery.signalsMCPDeliveryAfterDispatch {
                        _ = await w25_signalMCPInstructionDeliveredIfIdentityMatches(
                            for: session,
                            expectedIdentity: activeDispatchWakeIdentity,
                            targetScope: originalScope
                        )
                    }
                } else {
                    if delivery == .queuedClaudeInterrupt {
                        _ = await w25_wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            targetScope: originalScope,
                            toolExecutionRuntime: toolExecutionRuntime
                        )
                    }
                    try await w25_startQueuedProviderSteeringForMCPDispatch(
                        delivery: delivery,
                        session: session,
                        targetScope: originalScope,
                        ensureRunService: ensureRunService
                    )
                    if delivery.isActiveRunDispatch, delivery != .queuedClaudeInterrupt {
                        _ = await w25_wakeMCPWaitersForActiveDispatch(
                            delivery: delivery,
                            session: session,
                            sessionID: sessionID,
                            steeringMessage: trimmedText,
                            expectedIdentity: activeDispatchWakeIdentity,
                            targetScope: originalScope,
                            toolExecutionRuntime: toolExecutionRuntime
                        )
                    }
                    if signalsDeliveryAfterDispatch {
                        await originalScope.mcp.signalMCPInstructionDelivered(for: session)
                    }
                }
                originalScope.mcp.handleObservedMCPStateChange(for: session)
                return delivery
            case let .blocked(message):
                if let codexAttemptID {
                    AgentSessionComposerSubmitRuntime.cancelCodexInput(codexAttemptID, for: session)
                }
                throw MCPError.invalidParams(message.isEmpty ? "Unable to deliver the instruction." : message)
            }
        } onCancel: { [weak self] in
            guard let self, let codexAttemptID else { return }
            Task {
                await self.w25_cancelCodexSteerAck(
                    tabID: tabID,
                    sessionObjectID: sessionObjectID,
                    attemptID: codexAttemptID
                )
            }
        }
    }

    func w25_applyBoundInteractionResponse(
        kind: AgentRunMCPSnapshot.Interaction.Kind,
        interactionID: UUID,
        payload: AgentMCPInteractionResponsePayload,
        command: AgentSessionRuntimeStore.Command,
        approvalStore: ApplyEditsApprovalStore,
        validateResolution: ((AgentPendingInteractionResolution) throws -> Void)? = nil
    ) throws {
        let interactions = w25_interactions(approvalStore: approvalStore)
        let session = command.writer.session
        let resolution = try interactions.mcpPendingInteractionResolution(
            for: session,
            kind: kind,
            interactionID: interactionID,
            payload: payload
        )
        try validateResolution?(resolution)
        try interactions.applyPendingInteractionResolution(resolution, command: command)
        scope.mcp.handleObservedMCPStateChange(for: session)
    }

    func w25_mcpResolvePendingInteraction(
        sessionID: UUID,
        interactionID: UUID,
        payload: AgentMCPInteractionResponsePayload,
        approvalStore: ApplyEditsApprovalStore,
        dispatchInstruction: @escaping @MainActor (String) async throws -> AgentMCPInstructionDispatch
    ) async throws -> AgentMCPInstructionDispatch? {
        guard let session = scope.mcp.controlledWriter(sessionID: sessionID)?.session,
              let command = try w25_runtimeCommand(sessionID: sessionID),
              command.writer.session === session
        else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        let interactions = w25_interactions(approvalStore: approvalStore)
        return try await interactions.resolveMCPResponse(
            command: command,
            interactionID: interactionID,
            payload: payload
        ) { text in
            try await dispatchInstruction(text)
        }
    }

    // MARK: - MCP Target Admission

    func w25_hasRetainedProvisionalRecoveryAuthority(
        sessionID: UUID,
        discardAuthorityID: UUID
    ) async -> Bool {
        scope.mcp.outstandingProvisionalTargets.values.contains { target in
            target.sessionID == sessionID
                && target.discardAuthorityID == discardAuthorityID
                && target.recoveryClaim?.state != .accepted
                && target.recoveryClaim?.state != .complete
        }
    }

    func w25_activeAgentSessionID(
        forTabID tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier? = nil
    ) async -> UUID? {
        guard let session = scope.sessions[tabID],
              expectedSessionObjectID.map({ ObjectIdentifier(session) == $0 }) ?? true
        else { return nil }
        return session.activeAgentSessionID
    }

    func w25_makeCreationClaim(workspaceID: UUID) async -> AgentSessionCreationClaim {
        AgentSessionCreationClaim(workspaceID: workspaceID)
    }

    func w25_creationHandle(
        for creation: AgentSessionCreationClaim?
    ) async -> AgentSessionCreationHandle? {
        creation?.creationHandle
    }

    func w25_requireFrozenMCPSessionRuntime(
        tabID: UUID,
        sessionID: UUID,
        requiresHydratedRuntime: Bool
    ) async throws {
        if let liveSession = scope.sessions[tabID] {
            guard liveSession.activeAgentSessionID == sessionID else {
                throw MCPError.invalidParams(
                    "The requested tab and Agent session runtime changed after its selector was frozen."
                )
            }
        } else if requiresHydratedRuntime {
            throw MCPError.invalidParams(
                "The requested Agent session runtime disappeared while its target was prepared."
            )
        }
    }

    func w25_verifyHydratedResumedSession(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedSessionID: UUID
    ) async throws {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID,
              hydrated.activeAgentSessionID == expectedSessionID
        else {
            throw MCPError.invalidParams("The resumed Agent session changed during restoration.")
        }
        if let message = hydrated.operationAdmissionFailureMessage {
            throw MCPError.invalidParams(message)
        }
    }

    func w25_verifyExplicitTabUnbound(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier
    ) async -> Bool {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID
        else { return false }
        return hydrated.activeAgentSessionID == nil
    }

    func w25_verifyExplicitTabBound(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        intendedSessionID: UUID,
        creation: AgentSessionCreationClaim?
    ) async throws -> AgentSessionCreationHandle {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID,
              hydrated.activeAgentSessionID == intendedSessionID,
              let handle = creation?.creationHandle,
              hydrated.creationHandleIsCurrent(handle)
        else {
            throw MCPError.invalidParams("The target tab could not be bound to the intended Agent session.")
        }
        return handle
    }

    func w25_recordFreshCreationProvenance(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        creationKind: AgentModeViewModel.MCPSessionCreationKind,
        parentSessionID: UUID?
    ) async {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID
        else { return }
        switch creationKind {
        case let .oversightLane(creatorSessionID, _):
            AgentSessionComposerSubmitRuntime.recordOverseerCreator(creatorSessionID, for: hydrated)
        case .mcpControlled:
            AgentSessionComposerSubmitRuntime.recordSubagentOwner(parentSessionID, for: hydrated)
        case .human:
            break
        }
        scope.noteDirectoryStateChanged(for: hydrated)
        w25_refreshSnapshotCache(for: hydrated)
    }

    func w25_verifyLiveSessionID(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedSessionID: UUID,
        failureMessage: String
    ) async throws {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID,
              hydrated.activeAgentSessionID == expectedSessionID
        else {
            throw MCPError.invalidParams(failureMessage)
        }
    }

    func w25_verifyExistingSessionRuntime(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedSessionID: UUID
    ) async throws -> UUID? {
        guard let hydrated = scope.sessions[tabID],
              ObjectIdentifier(hydrated) == expectedSessionObjectID,
              hydrated.activeAgentSessionID == expectedSessionID
        else {
            throw MCPError.invalidParams(
                "The requested Agent session runtime changed while its target was prepared."
            )
        }
        return hydrated.parentSessionID
    }

    func w25_recordLifecycleEvent(
        authority: AgentSessionLifecycleAuthority,
        event: AgentSessionLifecycleAuthority.Event
    ) async {
        authority.record(event)
    }

    func w25_decideLifecycleAdmission(
        authority: AgentSessionLifecycleAuthority,
        persistence: WorkspacePersistenceOutcome,
        targetWorkspaceID: UUID,
        bindingStillCurrent: Bool
    ) async -> AgentSessionLifecycleAuthority.AdmissionDecision {
        authority.decideAdmission(
            persistence: persistence,
            targetWorkspaceID: targetWorkspaceID,
            bindingStillCurrent: bindingStillCurrent
        )
    }

    func w25_effectiveWorkflowRouteToolSupport() async -> MCPRouteToolSupport {
        effectiveWorkflowRouteToolSupport
    }

    func w25_makeLaneAdmissionFailure(
        result: WorkspaceAgentFreshAdmission.Result
    ) async -> AgentSessionLaneAdmissionFailure? {
        AgentSessionLaneAdmissionFailure(result: result)
    }

    func w25_freshCreationTabIDIfCurrent(
        _ creation: AgentSessionCreationHandle
    ) async -> (tabID: UUID, workspaceID: UUID)? {
        let tabID = creation.session.tabID
        guard scope.sessions[tabID] === creation.session,
              creation.session.creationHandleIsCurrent(creation)
        else { return nil }
        return (tabID, creation.workspaceID)
    }

    func w25_retireUnpublishedCreation(
        tabID: UUID,
        creation: AgentSessionCreationHandle,
        transcriptRestoration: AgentTranscriptRestorationStore
    ) async -> Bool {
        guard scope.sessions[tabID] === creation.session,
              creation.session.creationHandleIsCurrent(creation)
        else { return false }
        AgentSessionComposerSubmitRuntime.retireUnpublishedCreation(creation.session)
        transcriptRestoration.removeTab(tabID)
        scope.removeSession(tabID: tabID)
        _ = w25_notifySessionChanged(tabID: tabID)
        return true
    }

    func w25_sessionMatchesActiveID(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        expectedSessionID: UUID?
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        return session.activeAgentSessionID == expectedSessionID
    }

    func w25_bindingTransitionGeneration(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier
    ) async -> UInt64? {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return nil }
        return session.bindingTransitionGeneration
    }

    func w25_verifyProvisionalBindingStillCurrent(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        installedBinding: AgentPersistentSessionBindingIdentity,
        transitionGeneration: UInt64,
        freshCreation: AgentSessionCreationClaim
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        return session.persistentSessionBindingIdentity == installedBinding
            && session.bindingTransitionGeneration == transitionGeneration
            && freshCreation.creationHandle.map { session.creationHandleIsCurrent($0) } == true
    }

    func w25_sessionMatchesBindingAndGeneration(
        tabID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        installedBinding: AgentPersistentSessionBindingIdentity,
        transitionGeneration: UInt64
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        return session.persistentSessionBindingIdentity == installedBinding
            && session.bindingTransitionGeneration == transitionGeneration
    }

    func w25_retainExistingTabBinding(
        claim: AgentProvisionalAdmissionClaim,
        wasForegroundDraft: Bool = false
    ) async {
        claim.retainExistingTabBinding(wasForegroundDraft: wasForegroundDraft)
    }

    func w25_retainProvisionalRename(
        claim: AgentProvisionalAdmissionClaim,
        applied: String,
        original: String
    ) async {
        claim.retainProvisionalRename(applied: applied, original: original)
    }

    private func w25_syncProvisionalTargetsCache() {
        let targets = scope.mcp.outstandingProvisionalTargets
        var unsettled: Set<UUID> = []
        var states: [UUID: AgentProvisionalAdmissionClaim.State] = [:]
        for (recoveryID, target) in targets {
            if let state = target.recoveryClaim?.state {
                states[recoveryID] = state
                if state != .accepted, state != .complete, let sessionID = target.sessionID {
                    unsettled.insert(sessionID)
                }
            } else if let sessionID = target.sessionID {
                unsettled.insert(sessionID)
            }
        }
        w25SnapshotCache.withLock { cache in
            cache.provisionalTargetsByRecoveryID = targets
            cache.provisionalClaimStateByRecoveryID = states
            cache.unsettledProvisionalSessionIDs = unsettled
        }
    }

    func w25_markProvisionalClaimAccepted(_ claim: AgentProvisionalAdmissionClaim?) {
        claim?.markAccepted()
        w25_syncProvisionalTargetsCache()
    }

    func w25_provisionalClaimState(
        _ claim: AgentProvisionalAdmissionClaim
    ) async -> AgentProvisionalAdmissionClaim.State {
        claim.state
    }

    func w25_provisionalClaimRecoveryMutation(
        _ claim: AgentProvisionalAdmissionClaim
    ) async -> AgentProvisionalAdmissionClaim.RecoveryMutation {
        claim.recoveryMutation
    }

    func w25_markProvisionalClaimComplete(_ claim: AgentProvisionalAdmissionClaim) async {
        _ = claim.markComplete()
        w25_syncProvisionalTargetsCache()
    }

    func w25_beginProvisionalWorkspaceRecovery(_ claim: AgentProvisionalAdmissionClaim) async -> Bool {
        claim.beginWorkspaceRecovery()
    }

    func w25_resumeBlockedProvisionalWorkspaceRecovery(_ claim: AgentProvisionalAdmissionClaim) async -> Bool {
        claim.resumeBlockedWorkspaceRecovery()
    }

    func w25_markProvisionalWorkspaceRecovered(_ claim: AgentProvisionalAdmissionClaim) async -> Bool {
        claim.markWorkspaceRecovered()
    }

    func w25_markProvisionalBlockedForManualRecovery(
        _ claim: AgentProvisionalAdmissionClaim,
        category: WorkspacePersistenceFailureCategory
    ) async {
        _ = claim.markBlockedForManualRecovery(category)
    }

    func w25_hasOtherOutstandingProvisionalTargets(
        sessionID: UUID,
        excludingDiscardAuthorityID discardAuthorityID: UUID
    ) async -> Bool {
        scope.mcp.outstandingProvisionalTargets.values.contains { target in
            target.sessionID == sessionID
                && target.discardAuthorityID != discardAuthorityID
                && target.recoveryClaim?.state != .accepted
                && target.recoveryClaim?.state != .complete
        }
    }

    func w25_registerOutstandingProvisionalTarget(
        _ target: AgentModeViewModel.MCPSessionTarget,
        recoveryID: UUID
    ) {
        if let state = target.recoveryClaim?.liveState, state == .accepted || state == .complete {
            scope.mcp.outstandingProvisionalTargets.removeValue(forKey: recoveryID)
        } else {
            scope.mcp.outstandingProvisionalTargets[recoveryID] = target
        }
        w25_syncProvisionalTargetsCache()
    }

    nonisolated func w25_outstandingProvisionalTargetMatchesSnapshot(
        _ target: AgentModeViewModel.MCPSessionTarget
    ) -> Bool {
        guard let claim = target.recoveryClaim,
              claim.identity.tabID == target.tabID,
              claim.identity.sessionID == target.sessionID,
              let registered = w25SnapshotCache.withLock({ $0.provisionalTargetsByRecoveryID[claim.identity.recoveryID] })
        else { return false }
        return registered.tabID == target.tabID
            && registered.sessionID == target.sessionID
            && registered.origin == target.origin
            && registered.lifecycleIdentity == target.lifecycleIdentity
            && registered.discardAuthorityID == target.discardAuthorityID
            && registered.recoveryClaim === claim
    }

    nonisolated func w25_hasUnsettledProvisionalTargetSnapshot(sessionID: UUID) -> Bool {
        w25SnapshotCache.withLock { $0.unsettledProvisionalSessionIDs.contains(sessionID) }
    }

    func w25_outstandingProvisionalTargetMatches(
        _ target: AgentModeViewModel.MCPSessionTarget
    ) -> Bool {
        guard let claim = target.recoveryClaim,
              claim.identity.tabID == target.tabID,
              claim.identity.sessionID == target.sessionID,
              let registered = scope.mcp.outstandingProvisionalTargets[claim.identity.recoveryID]
        else { return false }
        return registered.tabID == target.tabID
            && registered.sessionID == target.sessionID
            && registered.origin == target.origin
            && registered.lifecycleIdentity == target.lifecycleIdentity
            && registered.discardAuthorityID == target.discardAuthorityID
            && registered.recoveryClaim === claim
    }

    func w25_outstandingProvisionalTargetMatchesAsync(
        _ target: AgentModeViewModel.MCPSessionTarget
    ) async -> Bool {
        w25_outstandingProvisionalTargetMatches(target)
    }

    func w25_removeOutstandingProvisionalTarget(recoveryID: UUID) {
        scope.mcp.outstandingProvisionalTargets.removeValue(forKey: recoveryID)
        w25_syncProvisionalTargetsCache()
    }

    func w25_hasUnsettledProvisionalTarget(sessionID: UUID) -> Bool {
        scope.mcp.outstandingProvisionalTargets.values.contains {
            $0.sessionID == sessionID
                && $0.recoveryClaim?.state != .accepted
                && $0.recoveryClaim?.state != .complete
        }
    }

    func w25_mcpSettledLiveSessionForStop(sessionID: UUID) throws -> AgentTabSession? {
        guard let writer = try w25_runtimeWriter(sessionID: sessionID),
              writer.scope === scope
        else { return nil }
        let command = try writer.admitCommand().get()
        return scope.mcp.settledSession(for: command.writer)
    }

    func w25_hasAnyLiveSession(sessionID: UUID) async -> Bool {
        scope.sessions.values.contains { $0.activeAgentSessionID == sessionID }
    }

    func w25_removeOracleReviewContexts(sessionID: UUID) async {
        scope.mcp.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
    }

    func w25_detachProvisionalMCPSessionTarget(
        tabID: UUID,
        sessionID: UUID,
        expectedSessionObjectID: ObjectIdentifier,
        approvalStore: ApplyEditsApprovalStore,
        ensureRunService: @escaping @MainActor @Sendable () async -> Void,
        stillOwnsMainActorIdentity: @escaping @MainActor @Sendable () async -> Bool,
        cancelPersistedLoadOnMain: @escaping @MainActor @Sendable () async -> Void
    ) async -> Bool {
        guard let session = scope.sessions[tabID],
              ObjectIdentifier(session) == expectedSessionObjectID
        else { return false }
        let runAttempt = session.activeRunOwnership
        func stillOwnsRuntime() async -> Bool {
            guard await stillOwnsMainActorIdentity(),
                  scope.sessions[tabID] === session,
                  session.activeRunOwnership == nil || session.activeRunOwnership == runAttempt
            else { return false }
            return true
        }
        scope.mcp.mcpRemoveAgentRunOracleReviewContexts(sessionID: sessionID)
        if session.runState.isActive {
            if scope.execution == nil {
                await ensureRunService()
            }
            if let execution = scope.execution {
                await execution.cancelRun(
                    tabID: tabID,
                    session: session,
                    intent: .runtimeShutdown,
                    completion: .terminalTeardownCompleted
                )
            }
            guard await stillOwnsRuntime() else { return false }
        }
        await cancelPersistedLoadOnMain()
        AgentSessionComposerSubmitRuntime.detachProvisionalTarget(session)
        guard await stillOwnsRuntime() else { return false }
        if let context = session.mcpControlContext, context.sessionID == sessionID {
            _ = await scope.mcp.deactivateControlContext(
                session: session,
                expectedContext: context,
                approvalStore: approvalStore,
                cleanupRegistration: true
            )
            guard await stillOwnsRuntime() else { return false }
        }
        return true
    }
}
