import Combine
import Foundation
import MCP
import OSLog
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptCodexProvider
import RepoPromptDomainRuntime
import RepoPromptFileSystem
import RepoPromptFoundation
import RepoPromptInstrumentation
import RepoPromptSettingsCore
import RepoPromptShared
import RepoPromptVCS
import RepoPromptWorkspaceContext
import RepoPromptWorkspaceCore
import SwiftUI

extension AgentModeViewModel {
    // MARK: - MCP Control Plane

    // The methods below service the MCP agent control plane (agent_run / agent_manage tools).
    // They are grouped here to make the control-plane boundary explicit.
    //
    // Related:
    // - Tool service:  Services/MCP/Agent/AgentRunMCPToolService.swift
    // - Tool service:  Services/MCP/Agent/AgentManageMCPToolService.swift
    // - Session store: Services/MCP/Agent/AgentRunSessionStore.swift
    // - Snapshot:      Services/MCP/Agent/AgentRunMCPSnapshot.swift
    // - Shared helpers: Services/MCP/Agent/AgentMCPToolHelpers.swift

    func teardownMCPControl(
        for session: TabSession,
        cleanupSessionStore: Bool,
        publishChanges: Bool = true,
        deactivateLiveControlContext: Bool = true,
        publishDetachedControlChange: Bool = true
    ) async {
        await runtimeHost.w25_teardownMCPControl(
            for: session,
            cleanupSessionStore: cleanupSessionStore,
            publishChanges: publishChanges,
            deactivateLiveControlContext: deactivateLiveControlContext,
            publishDetachedControlChange: publishDetachedControlChange,
            approvalStore: applyEditsApprovalStore,
            onPermissionReset: { [weak self] tabID in
                guard let self, publishChanges, tabID == currentTabID,
                      let liveSession = sessions[tabID]
                else { return }
                updatePermissionBindingState(from: liveSession)
            }
        )
    }

    func publishMCPStateChange(for session: TabSession) {
        let host = runtimeHost
        Task { [weak host, weak session] in
            guard let host, let session else { return }
            await host.w25_publishMCPStateChange(for: session)
        }
    }

    func wakeCurrentMCPWaitersForSteeringRequestFireAndForget(
        for session: TabSession,
        steeringMessage: String?,
        source: String,
        scope: AgentSessionRuntimeStore.Scope? = nil
    ) {
        let host = runtimeHost
        Task { @MainActor [weak host, weak session, scope] in
            guard let host, let session else { return }
            await host.w25_wakeCurrentMCPWaitersForSteeringRequest(
                for: session,
                steeringMessage: steeringMessage,
                source: source,
                targetScope: scope
            )
        }
    }

    /// Whether the given tab is currently MCP-controlled (reactive via `mcpControlledTabIDs`).
    func isMCPControlled(tabID: UUID?) -> Bool {
        guard let tabID else { return false }
        return mcpControlledTabIDs.contains(tabID)
    }

    func withMCPRunEpochTransition<T>(
        sessionID: UUID,
        kind: AgentRunEpochTransitionKind,
        operation: () async throws -> T
    ) async throws -> T {
        guard let command = try await runtimeCommand(sessionID: sessionID) else {
            throw MCPError.invalidParams("The requested agent run is no longer active.")
        }
        return try await command.writer.scope.mcp.withEpochTransition(command: command, kind: kind, operation: operation)
    }

    func mcpSnapshot(sessionID: UUID) async -> AgentRunMCPSnapshot? {
        await runtimeHost.w25_mcpSnapshot(sessionID: sessionID)
    }

    func mcpSnapshot(registration: AgentRunSessionStore.Registration) async -> AgentRunMCPSnapshot? {
        await runtimeHost.w25_mcpSnapshot(registration: registration)
    }

    func mcpSnapshot(cursor: AgentRunSessionStore.WaitCursor) async -> AgentRunMCPSnapshot? {
        await runtimeHost.w25_mcpSnapshot(cursor: cursor)
    }

    /// Resolves a session reference (UUID string only) against live sessions first,
    /// then falls back to persisted lookup. Returns nil if not found.
    func mcpResolveSessionID(
        reference: String,
        workspace: WorkspaceModel
    ) async throws -> UUID? {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let parsedUUID = UUID(uuidString: trimmed) else { return nil }

        let matchingWorkspaceTabIDs = Set(
            workspace.composeTabs.compactMap { tab in
                tab.activeAgentSessionID == parsedUUID ? tab.id : nil
            }
        )
        // Check live sessions
        if await runtimeHost.w25_hasLiveMCPSession(
            parsedUUID: parsedUUID,
            workspaceMatchingTabIDs: matchingWorkspaceTabIDs
        ) {
            return parsedUUID
        }
        // Check workspace compose tabs
        if !matchingWorkspaceTabIDs.isEmpty {
            return parsedUUID
        }
        // Check session index
        if ownerValidatedSessionIndex[parsedUUID] != nil,
           sessionIndexStore.sessionIndexOwner?.workspaceID == workspace.id
        {
            return parsedUUID
        }
        // Fall back to persisted
        let resolved = try await AgentSessionDataService.shared.resolveAgentSessionID(
            reference: trimmed,
            for: workspace
        )
        #if DEBUG
            await test_afterMCPPersistedSessionResolution?(workspace.id)
        #endif
        guard workspaceManager?.activeWorkspaceID == workspace.id else {
            throw MCPError.invalidParams(
                "The active workspace changed while the Agent session reference was resolved."
            )
        }
        return resolved
    }

    func requireCurrentMCPWorkspaceTarget(
        _ target: MCPSessionTarget,
        expectedWorkspaceID: UUID,
        allowMatchingControlledSession: Bool = false
    ) async throws {
        guard workspaceManager?.activeWorkspaceID == expectedWorkspaceID,
              let sessionID = target.sessionID
        else {
            throw MCPError.invalidParams(
                "The active workspace or Agent session target changed before the operation completed."
            )
        }
        let workspaceOwnsTarget = workspaceManager?.workspaces.first(where: {
            $0.id == expectedWorkspaceID
        })?.composeTabs.contains(where: {
            $0.id == target.tabID && $0.activeAgentSessionID == sessionID
        }) == true
        let isCreationCurrent = target.creationHandle.map { freshSessionCreationIsCurrent($0) } ?? false
        let result = try await runtimeHost.w25_checkCurrentMCPWorkspaceTarget(
            tabID: target.tabID,
            sessionID: sessionID,
            creationHandle: target.creationHandle,
            allowMatchingControlledSession: allowMatchingControlledSession,
            workspaceOwnsTarget: workspaceOwnsTarget,
            isCreationCurrent: { _ in isCreationCurrent }
        )
        if result == .requiresLifecycleAdmission {
            try requireCurrentAgentSessionLifecycleAdmission(target)
        }
    }

    struct MCPWorkspaceTargetAuthority {
        let target: MCPSessionTarget
        let expectedWorkspaceID: UUID
        let allowMatchingControlledSession: Bool
    }

    func mcpValidateAgentRunSpawnAllowed(
        sourceTabID: UUID?,
        isExploreOnly: Bool = false
    ) async throws {
        try await runtimeHost.w25_validateAgentRunSpawnAllowed(
            sourceTabID: sourceTabID,
            isExploreOnly: isExploreOnly
        )
    }

    func mcpSpawnParentSessionID(sourceTabID: UUID?) -> UUID? {
        guard let sourceTabID,
              let snapshot = runtimeHost.w25_cachedTabSnapshot(for: sourceTabID),
              snapshot.restorationReadiness.isAuthoritative,
              snapshot.operationAdmissionFailureMessage == nil
        else { return nil }
        return snapshot.activeAgentSessionID
    }

    func mcpReconcileRoutedSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) async throws -> [AgentSessionWorktreeBinding] {
        let previousLocation = worktreeOversightLocationSnapshot(forTabID: target.tabID)
        return try await runtimeHost.w25_mcpReconcileRoutedSpawnWorktreeBindings(
            sourceTabID: sourceTabID,
            expectedParentSessionID: expectedParentSessionID,
            targetTabID: target.tabID,
            targetSessionID: target.sessionID,
            didCommit: { [self] session, change in
                presentInheritedBindings(change, on: session, from: previousLocation)
            }
        )
    }

    private func presentInheritedBindings(
        _ change: AgentSessionWorktreeRuntime.WorktreeBindingsChange, on session: TabSession,
        from previousLocation: AgentSessionWorktreeRuntime.OversightLocationSnapshot?
    ) {
        // A different chat may now occupy the tab. Only project the original writer's current bindings.
        guard sessions[change.tabID] === session, let live = session.liveProjectionMirror(),
              live.activeAgentSessionID == change.sessionID,
              live.worktreeBindings.worktreeBindingSummaries == change.bindingSummaries else { return }
        w25_tabSessionSnapshotsByTabID[change.tabID]?.worktreeBindings = live.worktreeBindings
        presentWorktreeBindingChange(change, from: previousLocation)
    }

    func mcpRequireRoutedSpawnWorktreeBindings(
        _ expectedBindings: [AgentSessionWorktreeBinding],
        expectedParentSessionID: UUID,
        target: MCPSessionTarget
    ) async throws {
        try await runtimeHost.w25_mcpRequireRoutedSpawnWorktreeBindings(
            expectedBindings,
            expectedParentSessionID: expectedParentSessionID,
            targetTabID: target.tabID,
            targetSessionID: target.sessionID
        )
    }

    func mcpReconcileExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) async throws {
        let previousLocation = worktreeOversightLocationSnapshot(forTabID: target.tabID)
        try await runtimeHost.w25_mcpReconcileExplicitTabSpawnWorktreeBindings(
            sourceTabID: sourceTabID,
            expectedSourceSessionID: expectedSourceSessionID,
            expectedBindings: expectedBindings,
            targetTabID: target.tabID,
            targetSessionID: target.sessionID,
            didCommit: { [self] session, change in
                presentInheritedBindings(change, on: session, from: previousLocation)
            }
        )
    }

    func mcpRequireExplicitTabSpawnWorktreeBindings(
        sourceTabID: UUID,
        expectedSourceSessionID: UUID,
        expectedBindings: [AgentSessionWorktreeBinding],
        target: MCPSessionTarget
    ) async throws {
        try await runtimeHost.w25_mcpRequireExplicitTabSpawnWorktreeBindings(
            sourceTabID: sourceTabID,
            expectedSourceSessionID: expectedSourceSessionID,
            expectedBindings: expectedBindings,
            targetTabID: target.tabID,
            targetSessionID: target.sessionID
        )
    }

    func applySpawnParentSessionID(
        _ parentSessionID: UUID?,
        tabID: UUID,
        inheritWorktreeBindings: Bool = true,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async {
        guard let parentSessionID,
              let session = sessions[tabID],
              await (try? requireSessionConfigurationAdmission(session, creationHandle: creationHandle)) != nil
        else { return }
        let authoritativeParentTabID: UUID? = {
            guard case let .unique(parentTabID) = persistentBindingResolution(
                for: parentSessionID,
                using: makePersistentBindingResolutionSnapshot(for: [parentSessionID])
            ) else { return nil }
            return parentTabID
        }()
        let host = runtimeHost
        let sessionObjectID = ObjectIdentifier(session)
        guard let outcome = await host.w25_applySpawnParentSessionID(
            parentSessionID,
            tabID: tabID,
            expectedSessionObjectID: sessionObjectID,
            authoritativeParentTabID: authoritativeParentTabID,
            inheritWorktreeBindings: inheritWorktreeBindings
        ), runtimeHost === host else { return }

        repairSpawnParentSessionIndex(
            tabID: tabID,
            sessionID: outcome.sessionID,
            parentSessionID: outcome.effectiveParentSessionID,
            snapshot: outcome.indexSnapshot
        )
        rebuildAgentSessionLinkSubagentCensus()
        if outcome.didCopyParentWorktreeBindings, let liveSession = sessions[tabID] {
            updateWorktreeBindingSummariesInIndex(for: liveSession)
        }
        #if DEBUG
            perfRecorder.event("mcp.routing.applySpawnParentSessionID", tabID: tabID, fields: [
                "sessionID": outcome.sessionID.uuidString,
                "parentSessionID": outcome.effectiveParentSessionID.uuidString,
                "assignedParent": String(outcome.assignedParent),
                "inheritWorktreeBindings": String(inheritWorktreeBindings),
                "copiedWorktreeBindings": String(outcome.didCopyParentWorktreeBindings),
                "refreshedPermissionProfile": String(outcome.didRefreshMCPPermissionProfile),
                "taskLabel": outcome.taskLabelRaw ?? "nil",
                "originatingConnectionID": outcome.originatingConnectionID?.uuidString ?? "nil"
            ])
        #endif
        if tabID == currentTabID, let liveSession = sessions[tabID] {
            updatePermissionBindingState(from: liveSession)
        }
        if outcome.didCopyParentWorktreeBindings {
            syncComposerUIState(tabID: tabID)
            ui.statusPills.update(makeStatusPillsSnapshot())
        }
        syncSidebarUIState(refresh: true, reason: .parentRepair)
    }

    private func repairSpawnParentSessionIndex(
        tabID: UUID,
        sessionID: UUID,
        parentSessionID: UUID,
        snapshot: AgentSessionRuntimeHost.W25SpawnParentIndexSnapshot
    ) {
        if let existingEntry = ownerValidatedSessionIndex[sessionID] {
            let repairedEntry = AgentSessionIndexEntry(
                id: existingEntry.id,
                tabID: tabID,
                name: existingEntry.name,
                lastUserMessageAt: existingEntry.lastUserMessageAt,
                savedAt: existingEntry.savedAt,
                lastRunStateRaw: existingEntry.lastRunStateRaw,
                itemCount: existingEntry.itemCount,
                agentKindRaw: existingEntry.agentKindRaw,
                agentModelRaw: existingEntry.agentModelRaw,
                agentReasoningEffortRaw: existingEntry.agentReasoningEffortRaw,
                acpModelParameterSelections: existingEntry.acpModelParameterSelections,
                autoEditEnabled: existingEntry.autoEditEnabled,
                autoWakeOnOversightUpdates: existingEntry.autoWakeOnOversightUpdates,
                agentSessionLinkAutoWakeTargetSessionIDs: existingEntry.agentSessionLinkAutoWakeTargetSessionIDs,
                routineWakeIntervalEnabled: existingEntry.routineWakeIntervalEnabled,
                routineWakeIntervalSeconds: existingEntry.routineWakeIntervalSeconds,
                periodicIdleWakeEnabled: existingEntry.periodicIdleWakeEnabled,
                periodicIdleWakeIntervalSeconds: existingEntry.periodicIdleWakeIntervalSeconds,
                parentSessionID: parentSessionID,
                createdByOverseerSessionID: existingEntry.createdByOverseerSessionID,
                organizationalParentID: existingEntry.organizationalParentID,
                delegationScopeID: existingEntry.delegationScopeID,
                hasUnknownConversationContent: existingEntry.hasUnknownConversationContent,
                isMCPOriginated: existingEntry.isMCPOriginated || snapshot.isMCPOriginated,
                worktreeBindingSummaries: existingEntry.worktreeBindingSummaries,
                activeWorktreeMergeSummaries: existingEntry.activeWorktreeMergeSummaries,
                originWorkflowID: existingEntry.originWorkflowID,
                originWorkflowDisplayName: existingEntry.originWorkflowDisplayName,
                lastRunStartedAt: existingEntry.lastRunStartedAt
            )
            guard repairedEntry != existingEntry else { return }
            applyLocalSessionIndexUpsert(repairedEntry)
            return
        }
        upsertSessionIndex(
            sessionID: sessionID,
            tabID: tabID,
            name: resolvedSessionDisplayName(for: tabID),
            lastUserMessageAt: snapshot.lastUserMessageAt,
            savedAt: snapshot.lastActivityAt,
            lastRunStateRaw: snapshot.lastRunStateRaw,
            itemCount: snapshot.itemCount,
            agentKindRaw: snapshot.agentKindRaw,
            agentModelRaw: snapshot.agentModelRaw,
            agentReasoningEffortRaw: snapshot.persistedReasoningEffortRaw,
            autoEditEnabled: snapshot.autoEditEnabled,
            autoWakeOnOversightUpdates: snapshot.autoWakeOnUpdates,
            agentSessionLinkAutoWakeTargetSessionIDs: snapshot.autoWakeTargetSessionIDs,
            routineWakeIntervalEnabled: snapshot.routineWakeIntervalEnabled,
            routineWakeIntervalSeconds: snapshot.routineWakeIntervalSeconds,
            periodicIdleWakeEnabled: snapshot.periodicIdleWakeEnabled,
            periodicIdleWakeIntervalSeconds: snapshot.periodicIdleWakeIntervalSeconds,
            parentSessionID: parentSessionID,
            isMCPOriginated: snapshot.isMCPOriginated
        )
    }

    func mcpConfigureSession(
        tabID: UUID,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        modelParameterSelections: [ACPModelParameterSelection] = [],
        requireInactiveRunState: Bool = false,
        expectedTarget: PersistentBindingTransitionToken? = nil,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: MCPWorkspaceTargetAuthority? = nil,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws {
        try Task.checkCancellation()
        if let expectedTarget, !persistentBindingTransitionIsCurrent(expectedTarget) {
            throw MCPError.invalidParams("The agent session binding changed before model configuration.")
        }
        let session = await ensureSessionReady(tabID: tabID, reconnectActiveProviders: creationHandle == nil)
        try Task.checkCancellation()
        let host = runtimeHost
        let sessionObjectID = ObjectIdentifier(session)
        let outcome = try await host.w25_mcpConfigureSession(
            tabID: tabID,
            expectedSessionObjectID: sessionObjectID,
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            modelParameterSelections: modelParameterSelections,
            requireInactiveRunState: requireInactiveRunState,
            creationHandle: creationHandle,
            normalizeSelection: { [weak self] selectedAgentRaw, selectedModelRaw in
                guard let self else {
                    return AgentModelCatalog.NormalizedAgentSelection(
                        agent: AgentProviderKind(rawValue: selectedAgentRaw) ?? .claudeCode,
                        modelRaw: selectedModelRaw
                    )
                }
                return normalizedSelection(
                    agentRaw: selectedAgentRaw,
                    modelRaw: selectedModelRaw,
                    preserveUnavailableAgent: true
                )
            },
            beforeCommit: {
                #if DEBUG
                    return test_beforeMCPSelectionCommit
                #else
                    return nil
                #endif
            }(),
            requireMainActorAuthority: { [weak self] in
                guard let self, let liveSession = sessions[tabID],
                      ObjectIdentifier(liveSession) == sessionObjectID
                else {
                    throw MCPError.invalidParams("The Agent session changed during model configuration.")
                }
                try validateDispatch?()
                try await requireSessionConfigurationAdmission(liveSession, creationHandle: creationHandle)
                if requireInactiveRunState || !modelParameterSelections.isEmpty,
                   let expectedTarget, !persistentBindingTransitionIsCurrent(expectedTarget)
                {
                    throw MCPError.invalidParams("The agent session binding changed before model configuration.")
                }
                if let workspaceAuthority {
                    try await requireCurrentMCPWorkspaceTarget(
                        workspaceAuthority.target,
                        expectedWorkspaceID: workspaceAuthority.expectedWorkspaceID,
                        allowMatchingControlledSession: workspaceAuthority.allowMatchingControlledSession
                    )
                }
            }
        )
        if tabID == currentTabID, let liveSession = sessions[tabID] {
            if outcome.permissionProfileChanged {
                updatePermissionBindingState(from: liveSession)
            }
            if outcome.parametersChanged {
                syncComposerUIState()
                syncRunInteractionUIState()
            }
            applySessionToBindings(liveSession)
        }
    }

    func usesSubagentPermissionPolicy(_ session: TabSession) async -> Bool {
        await runtimeHost.w25_usesSubagentPermissionPolicy(for: session)
    }

    /// Stages a launching tab's immutable review snapshot for the exact current child activation.
    /// Source/target provenance failures are retained on the context so non-review Agent work may
    /// continue, but a later delegated review cannot silently package the child tab instead.
    func mcpStageAgentRunOracleReviewSource(
        _ source: AgentRunOracleReviewSource,
        targetTabID: UUID,
        targetSessionID: UUID,
        expectedParentSessionID: UUID?
    ) async throws {
        guard let targetWorkspaceID = workspaceManager?.activeWorkspace?.id else {
            throw AgentRunOracleReviewUnavailableReason.targetWorkspaceMismatch
        }
        try await runtimeHost.w25_stageAgentRunOracleReviewSource(
            source,
            targetTabID: targetTabID,
            targetSessionID: targetSessionID,
            targetWorkspaceID: targetWorkspaceID,
            expectedParentSessionID: expectedParentSessionID
        )
    }

    func mcpDelegatedAgentRunOracleReviewContext(
        tabID: UUID, workspaceID: UUID, sessionID: UUID, runID: UUID
    ) async throws -> DelegatedAgentRunOracleReviewContext? {
        try await runtimeHost.w25_mcpDelegatedAgentRunOracleReviewContext(
            tabID: tabID,
            workspaceID: workspaceID,
            sessionID: sessionID,
            runID: runID
        )
    }

    func mcpHasAgentRunOracleReviewContextExpectation(tabID: UUID) async -> Bool {
        await runtimeHost.w25_mcpHasAgentRunOracleReviewContextExpectation(tabID: tabID)
    }

    @discardableResult
    func mcpActivateControlContext(
        forTabID tabID: UUID,
        sessionID: UUID,
        originatingConnectionID: UUID?,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        startPending: Bool = false,
        markSessionAsMCPOriginated: Bool = true,
        requireInactiveRunState: Bool = false,
        creationHandle: AgentSessionCreationHandle? = nil
    ) async throws -> AgentMCPControlContext {
        let admittedWindow = WindowStatesManager.shared.window(withID: windowID)
        var residentActivationTarget: MCPResidentTarget? = nil
        if creationHandle == nil {
            residentActivationTarget = try await mcpPreflightResidentActivation(sessionID: sessionID, admittedWindow: admittedWindow)
        }
        let session = await ensureSessionReady(tabID: tabID)
        if let residentActivationTarget {
            try await mcpRequireResidentActivationFence(residentActivationTarget)
        }
        let host = runtimeHost
        let sessionObjectID = ObjectIdentifier(session)
        return try await host.w25_mcpActivateControlContext(
            forTabID: tabID,
            expectedSessionObjectID: sessionObjectID,
            sessionID: sessionID,
            originatingConnectionID: originatingConnectionID,
            taskLabelKind: taskLabelKind,
            startPending: startPending,
            markSessionAsMCPOriginated: markSessionAsMCPOriginated,
            requireInactiveRunState: requireInactiveRunState,
            creationHandle: creationHandle,
            initialResidentEndpoint: residentActivationTarget?.endpoint,
            approvalStore: applyEditsApprovalStore,
            approvalScope: applyEditsScope(for: tabID),
            perfRecorder: perfRecorder,
            preflightLateResidentTarget: { [weak self] in
                guard let self, let liveSession = sessions[tabID],
                      ObjectIdentifier(liveSession) == sessionObjectID
                else { return nil }
                residentActivationTarget = try await mcpPreflightResidentActivation(
                    sessionID: sessionID,
                    admittedWindow: admittedWindow
                )
                guard residentActivationTarget?.session === liveSession else { return nil }
                return residentActivationTarget?.endpoint
            },
            validateMainActorOwner: { [weak self] ownership in
                guard let self, let liveSession = sessions[tabID],
                      ObjectIdentifier(liveSession) == sessionObjectID
                else {
                    throw MCPError.invalidParams(Self.mcpResidentTargetError)
                }
                try await requireSessionConfigurationAdmission(liveSession, creationHandle: creationHandle)
                if creationHandle == nil {
                    try await mcpRequireActivationOwnerFence(
                        residentActivationTarget,
                        session: liveSession,
                        ownership: ownership
                    )
                }
            },
            deactivateExistingSession: { [weak self] existingSessionID in
                await self?.mcpDeactivateControlContext(
                    sessionID: existingSessionID,
                    cleanupSessionStore: true
                )
            }
        )
    }

    func mcpDeactivateControlContext(
        sessionID: UUID,
        cleanupSessionStore: Bool = false
    ) async {
        await runtimeHost.w25_mcpDeactivateControlContext(
            sessionID: sessionID,
            cleanupSessionStore: cleanupSessionStore,
            approvalStore: applyEditsApprovalStore
        )
    }

    /// Failed resume attempts may release only the activation they created.
    /// Detach local ownership before suspension; later cleanup names the exact
    /// registration, so it cannot clear a successor installed while awaiting.
    func mcpDeactivateOwnedControlContext(
        sessionID: UUID,
        expectedContext: AgentMCPControlContext
    ) async -> Bool {
        await runtimeHost.w25_mcpDeactivateOwnedControlContext(
            sessionID: sessionID,
            expectedContext: expectedContext,
            approvalStore: applyEditsApprovalStore
        )
    }

    @discardableResult
    func mcpCleanupReactivatedControlContextIfCurrent(
        sessionID: UUID,
        activationID: UUID,
        registration: AgentRunSessionStore.Registration,
        reactivatedTarget: MCPSessionTarget?
    ) async -> Bool {
        guard await runtimeHost.w25_mcpControlContextMatchesForCleanup(
            sessionID: sessionID,
            activationID: activationID,
            registration: registration
        ) else { return false }
        await mcpDeactivateControlContext(sessionID: sessionID, cleanupSessionStore: true)
        if let reactivatedTarget {
            await mcpDiscardSessionTarget(reactivatedTarget)
        }
        return true
    }

    struct ActiveRunSteeringOriginIdentity: Equatable {
        let tabID: UUID
        let runID: UUID
        let runAttemptID: UUID?
    }

    func activeRunSteeringOriginIdentity(
        for session: TabSession
    ) async -> ActiveRunSteeringOriginIdentity? {
        await runtimeHost.w25_activeRunSteeringOriginIdentity(for: session)
    }

    func validatedSteeringOriginRunID(
        _ identity: ActiveRunSteeringOriginIdentity,
        session: TabSession,
        in scope: AgentSessionRuntimeStore.Scope? = nil
    ) async -> UUID? {
        await runtimeHost.w25_validatedSteeringOriginRunID(identity, session: session, in: scope)
    }

    func mcpDispatchInstruction(
        sessionID: UUID,
        text: String,
        allowStartingRun: Bool,
        workflow: AgentWorkflowDefinition? = nil,
        nativePreparedTurn: NativeSlashPreparedUserTurn? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        validateInitialStart: (@MainActor () async throws -> Void)? = nil,
        waitingInstructionReceipt: ((AgentSessionLinkManagedSteerSink) -> Void)? = nil
    ) async throws -> MCPInstructionDispatch {
        let host = runtimeHost
        return try await host.w25_mcpDispatchInstruction(
            sessionID: sessionID,
            text: text,
            allowStartingRun: allowStartingRun,
            workflow: workflow,
            hasRemoteAttachments: remoteAttachments?.isEmpty == false,
            remoteInterviewFirst: remoteInterviewFirst,
            toolExecutionRuntime: mcpServer?.routeResources.toolExecutionRuntime,
            isHostCurrent: { [weak self, weak host] in
                guard let self, let host else { return false }
                return runtimeHost === host
            },
            validateInitialStart: validateInitialStart.map { validate in
                { try await validate() }
            },
            ensureRunService: { [weak self] in
                _ = await self?.makeRunServiceAsync()
            },
            submitTurn: { [weak self] tabID, trimmedText, codexAttemptID, steeredRun in
                guard let self else {
                    return (.blocked(message: "The session changed. Retry the turn."), nil)
                }
                let previousSelectedWorkflow = selectedWorkflow
                if tabID == currentTabID { selectedWorkflow = workflow }
                defer {
                    if tabID == currentTabID { selectedWorkflow = previousSelectedWorkflow }
                }
                var pendingSwitchSubmission: Task<UserTurnSubmissionResult, Never>?
                let result: UserTurnSubmissionResult = if let nativePreparedTurn, let session = sessions[tabID] {
                    await submitPreparedUserTurn(
                        tabID: tabID,
                        session: session,
                        trimmedText: trimmedText,
                        attachmentsToSend: [],
                        taggedFilesToSend: [],
                        activeWorkflow: nativePreparedTurn.bubbleWorkflow,
                        nativePreparedTurn: nativePreparedTurn,
                        codexAttemptID: codexAttemptID,
                        steeredRun: steeredRun,
                        isLocalComposerInput: false,
                        remoteInterviewFirst: remoteInterviewFirst,
                        scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 }
                    )
                } else {
                    await submitUserTurn(
                        text: trimmedText,
                        tabID: tabID,
                        codexAttemptID: codexAttemptID,
                        steeredRun: steeredRun,
                        isLocalComposerInput: false,
                        remoteAttachments: remoteAttachments,
                        remoteInterviewFirst: remoteInterviewFirst,
                        scheduledProviderSwitchSubmission: { pendingSwitchSubmission = $0 },
                        waitingInstructionReceipt: waitingInstructionReceipt
                    )
                }
                return (result, pendingSwitchSubmission)
            }
        )
    }

    func applyBoundInteractionResponse(
        kind: AgentRunMCPSnapshot.Interaction.Kind,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        command: AgentSessionRuntimeStore.Command,
        validateResolution: ((AgentPendingInteractionResolution) throws -> Void)? = nil
    ) async throws {
        try await runtimeHost.w25_applyBoundInteractionResponse(
            kind: kind,
            interactionID: interactionID,
            payload: payload,
            command: command,
            approvalStore: applyEditsApprovalStore,
            validateResolution: validateResolution
        )
    }

    func mcpResolvePendingInteraction(
        sessionID: UUID,
        interactionID: UUID,
        payload: MCPInteractionResponsePayload,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> MCPInstructionDispatch? {
        try await runtimeHost.w25_mcpResolvePendingInteraction(
            sessionID: sessionID,
            interactionID: interactionID,
            payload: payload,
            approvalStore: applyEditsApprovalStore
        ) { [weak self] text in
            guard let self else {
                throw MCPError.invalidParams("The requested agent run is no longer active.")
            }
            var receipt: AgentSessionLinkManagedSteerSink?
            let delivery = try await mcpDispatchInstruction(
                sessionID: sessionID,
                text: text,
                allowStartingRun: false,
                workflow: workflow,
                waitingInstructionReceipt: { receipt = $0 }
            )
            // The reply can still be queued behind earlier input. Until the waiting turn takes it,
            // the prompt is unanswered and a following wait would return that same prompt.
            let outcome = await receipt?.awaitOutcome(
                timeoutSeconds: AgentSessionLinkExecutionRuntime.agentSessionLinkManagedSteerOutcomeTimeoutSeconds
            )
            switch outcome {
            case .delivered, nil: return delivery
            case let .notAccepted(message), let .unconfirmed(message): throw MCPError.invalidParams(message)
            }
        }
    }
}
