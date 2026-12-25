import Foundation
import MCP
import RepoPromptACPProviders
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptInstrumentation
import RepoPromptSettingsCore

extension AgentManageMCPToolService {
    func executeCreateSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.create_session.")
        }
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try await agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.create_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        // create_session always creates a new session — default to the effective engineer role when model_id is omitted.
        // Validate selection before creating a target to avoid phantom sessions on bad model_id.
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            defaultTaskLabel: .engineer,
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = Self.resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        // Scope-only: guardrails of every scope the creator belongs to, and auto-join stamping.
        let spawnAdmission = try await AgentSessionMCPBridge.delegationSpawnAdmit(creatorSessionID: spawnParentSessionID)
        let target: AgentModeViewModel.MCPSessionTarget
        do {
            let resolvedTarget = try await agentModeVM.mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: nil,
                createIfNeeded: true,
                sessionName: normalizedString(args["session_name"]),
                parentSessionID: spawnParentSessionID,
                inheritWorktreeBindings: false,
                expectedWorkspaceID: workspace.id
            )
            if resolvedTarget.origin == .createdNewTab, let createdSessionID = resolvedTarget.sessionID {
                await DelegationSpawnAdmission.stamp(
                    spawnAdmission, newSessionID: createdSessionID, viewModel: agentModeVM,
                    creationHandle: resolvedTarget.creationHandle
                )
            }
            // The new member is visible to the projector now; the reservation is not held any longer.
            await AgentSessionMCPBridge.delegationSpawnFinish(spawnAdmission)
            target = resolvedTarget
        } catch {
            await AgentSessionMCPBridge.delegationSpawnFinish(spawnAdmission)
            throw error
        }
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            // Validate explicit model parameters inside the discard-on-failure scope. A throw
            // during parsing/acquisition/validation/cancellation must not leak the allocated
            // target; for the Cursor path the parameters are parsed after target allocation and
            // rejected before configuration is applied. The effective workspace is resolved
            // from the same source the composer uses (`effectiveWorkspacePath(for:)`), so a
            // worktree-bound session validates against its real OpenCode config. A genuine
            // resolution failure (worktree unavailable/mismatched) or cancellation propagates
            // rather than silently acquiring from the repo root; only an explicitly absent
            // binding falls back.
            let createParameterWorkspacePath: String?
            do {
                createParameterWorkspacePath = try await agentModeVM.session(for: target.tabID, createIfNeeded: false)
                    .flatMap { try agentModeVM.effectiveWorkspacePath(for: $0) }
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: resolved.agent.flatMap { AgentProviderKind(rawValue: $0) },
                modelRaw: resolved.model,
                workspacePath: createParameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider
            )
            // A role-label create inherits the role's stored pin as a baseline, captured with
            // the role resolution above. Explicit request parameters override matching
            // identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: false
                ),
                creationHandle: target.creationHandle
            )
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try await agentModeVM.mcpApplyModelParameterSelections(
                tabID: target.tabID,
                selections: modelParameterSelections,
                creationHandle: target.creationHandle
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            guard let sessionID = target.sessionID else {
                throw MCPError.internalError("Failed to resolve created agent session ID.")
            }
            try await agentModeVM.mcpActivateControlContext(
                forTabID: target.tabID,
                sessionID: sessionID,
                originatingConnectionID: metadata.connectionID,
                taskLabelKind: selection.taskLabelKind,
                startPending: false,
                creationHandle: target.creationHandle
            )
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id
            )
            try Task.checkCancellation()
            guard await agentModeVM.commitConfiguredSessionCreation(target: target) else {
                throw MCPError.internalError("Failed to persist the configured agent session.")
            }
            try Task.checkCancellation()
        } catch {
            agentModeVM.failSessionCreation(
                target.creationHandle,
                message: "This session did not finish its initial configuration. Create a new session."
            )
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = await agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to create agent session state.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return await .object(AgentSessionMCPBridge.sessionSummaryObject(session, id: nil, name: sessionName))
    }

    func executeResumeSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.resume_session.")
        }
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        let sourceTabID = await resolveSpawnSourceTabID(metadata)
        try await agentModeVM.mcpValidateAgentRunSpawnAllowed(sourceTabID: sourceTabID)
        let spawnParentSessionID = await resolveSpawnParentSessionID(metadata, targetWindow)
        if sourceTabID != nil, spawnParentSessionID == nil {
            throw MCPError.invalidParams(
                "agent_manage.resume_session was routed from an Agent Mode run, but its source Agent session is unavailable. Reconnect the agent MCP client or retry after the source session finishes loading."
            )
        }
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw Self.notFound(sessionReference)
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageResume,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )
        _ = try await agentModeVM.mcpPreflightResidentActivation(sessionID: sessionID)
        let selection = try AgentMCPSelectionResolver.resolve(
            modelID: normalizedString(args["model_id"]),
            availability: targetWindow.apiSettingsViewModel.agentModeAvailabilityContext,
            workspaceID: workspace.id
        )
        let resolved = Self.resolvedModelAndEffort(agentRaw: selection.agentRaw, modelRaw: selection.modelRaw, args: args)
        let target = try await agentModeVM.mcpResolveOrCreateSessionTarget(
            tabID: nil,
            sessionID: sessionID,
            createIfNeeded: true,
            sessionName: nil,
            parentSessionID: spawnParentSessionID,
            inheritWorktreeBindings: false,
            expectedWorkspaceID: workspace.id
        )
        let precheck = await AgentSessionMCPBridge.sessionResumePrecheck(
            await agentModeVM.session(for: target.tabID, createIfNeeded: false),
            sessionID: sessionID
        )
        let hadMatchingMCPControl = precheck.hadMatchingMCPControl
        let expectedConfigurationTarget = precheck.transitionToken
        var ownedActivation: AgentModeViewModel.AgentMCPControlContext?
        do {
            #if DEBUG
                await testAfterTargetResolution?(target)
            #endif
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            let hydratedSession = await agentModeVM.ensureSessionReady(tabID: target.tabID)
            let hydratedInfo = await AgentSessionMCPBridge.sessionResumeHydratedInfo(hydratedSession)
            let hasExplicitConfigurationChange = normalizedString(args["model_id"]) != nil
                || normalizedString(args["reasoning_effort"]) != nil
                || args["model_parameters"] != nil
            if hydratedInfo.isActive, hasExplicitConfigurationChange {
                throw MCPError.invalidParams(
                    "Cannot change model settings while this session is actively running. Retry resume_session after the current run completes."
                )
            }
            let parameterAgentRaw = resolved.agent ?? hydratedInfo.selectedAgentRaw
            let parameterModelRaw = resolved.model ?? hydratedInfo.selectedModelRaw
            // Acquire metadata for the session's effective workspace (the composer's source),
            // not the repo root — a worktree-bound session may resolve a different OpenCode
            // config. A genuine resolution failure or cancellation propagates: silently falling
            // back to the repo root reintroduces the original mis-scope. Only an explicitly
            // absent binding falls back.
            let parameterWorkspacePath: String?
            do {
                parameterWorkspacePath = try agentModeVM.effectiveWorkspacePath(for: hydratedSession)
                    ?? workspace.repoPaths.first
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MCPError.invalidParams(
                    "Failed to resolve the session workspace for model parameter validation: \(error.localizedDescription)"
                )
            }
            let explicitModelParameterSelections = try await AgentMCPModelParameterSupport.resolve(
                value: args["model_parameters"],
                agent: AgentProviderKind(rawValue: parameterAgentRaw),
                modelRaw: parameterModelRaw,
                workspacePath: parameterWorkspacePath,
                oneShot: openCodeOneShotObservationProvider
            )
            // A role-label resume inherits the role's stored pin as a baseline. Explicit request
            // parameters override matching identities; a compound
            // model_id inherits nothing, because the resolver hands back no baseline for one — which
            // is why the merge needs no role check here.
            let modelParameterSelections = AgentMCPModelParameterSupport.merged(
                inherited: selection.modelParameterSelections,
                explicit: explicitModelParameterSelections
            )
            // Resume adopts the live session's existing control registration. Re-registering the
            // same persistent session expires in-flight waiters and splits poll state from the UI.
            #if DEBUG
                await test_resumeSetupBoundary?(false)
            #endif
            if !hadMatchingMCPControl {
                ownedActivation = try await agentModeVM.mcpActivateControlContext(
                    forTabID: target.tabID,
                    sessionID: sessionID,
                    originatingConnectionID: metadata.connectionID,
                    taskLabelKind: selection.taskLabelKind,
                    startPending: false,
                    // Apps may delete the chats they made. Reopening a user's chat doesn't make it one.
                    markSessionAsMCPOriginated: false,
                    requireInactiveRunState: hasExplicitConfigurationChange
                )
                try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                    target,
                    expectedWorkspaceID: workspace.id
                )
            }
            #if DEBUG
                await test_resumeSetupBoundary?(true)
            #endif
            try await agentModeVM.mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: resolved.agent,
                modelRaw: resolved.model,
                reasoningEffortRaw: resolved.effort,
                modelParameterSelections: modelParameterSelections,
                requireInactiveRunState: hasExplicitConfigurationChange,
                expectedTarget: hasExplicitConfigurationChange ? expectedConfigurationTarget : nil,
                workspaceAuthority: .init(
                    target: target,
                    expectedWorkspaceID: workspace.id,
                    allowMatchingControlledSession: hadMatchingMCPControl
                )
            )
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
            try await bindCurrentRequestToTab(target.tabID, metadata)
            try await agentModeVM.requireCurrentMCPWorkspaceTarget(
                target,
                expectedWorkspaceID: workspace.id,
                allowMatchingControlledSession: hadMatchingMCPControl
            )
        } catch {
            // A run admitted during awaited setup owns its live context and tab.
            // Settle this request's captured target without tearing down that newer owner.
            let catchState = await AgentSessionMCPBridge.sessionResumeCatchState(
                await agentModeVM.session(for: target.tabID, createIfNeeded: false),
                expectedToken: expectedConfigurationTarget
            )
            if catchState.isActiveOrChanged {
                if target.recoveryClaim != nil {
                    do {
                        try agentModeVM.requireCurrentAgentSessionLifecycleAdmission(target)
                        agentModeVM.mcpAcceptSessionTarget(target)
                    } catch {
                        _ = await agentModeVM.mcpDiscardSessionTarget(target)
                    }
                } else {
                    _ = await agentModeVM.mcpDiscardSessionTarget(target)
                }
                throw error
            }
            if !hadMatchingMCPControl {
                if let ownedActivation {
                    guard await agentModeVM.mcpDeactivateOwnedControlContext(
                        sessionID: sessionID,
                        expectedContext: ownedActivation
                    ) else { throw error }
                } else if catchState.hasControlContext {
                    // Failed activation cleaned its own registration. A current
                    // context belongs to another attempt and must survive.
                    throw error
                }
            }
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw error
        }
        guard let session = await agentModeVM.session(for: target.tabID, createIfNeeded: false) else {
            await agentModeVM.mcpDiscardSessionTarget(target)
            throw MCPError.internalError("Failed to hydrate resumed session.")
        }
        agentModeVM.mcpAcceptSessionTarget(target)
        let sessionName = targetWindow.workspaceManager.composeTab(with: target.tabID)?.name ?? "Agent Session"
        return await .object(AgentSessionMCPBridge.sessionSummaryObject(session, id: sessionID, name: sessionName))
    }

    func executeStopSession(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        let sessionReference = try requireNonEmptyString(args["session_id"], name: "session_id")
        let agentModeVM = targetWindow.agentModeViewModel
        let trimmedReference = sessionReference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawUUID = UUID(uuidString: trimmedReference),
           let (writer, host) = await AgentSessionMCPBridge.detachedCanonicalWriter(
               sessionID: rawUUID, localScope: agentModeVM.runtimeSessionStore
           )
        {
            try await AgentSessionTargetOperationGuard.require(
                operation: .manageStop,
                caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
                sessionID: rawUUID,
                reference: sessionReference,
                agentModeVM: agentModeVM,
                workspace: targetWindow.workspaceManager.activeWorkspace
            )
            guard let reply = await AgentSessionMCPBridge.stopDetachedSession(writer: writer, host: host) else {
                throw Self.notLive(sessionReference)
            }
            return reply
        }
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.stop_session.")
        }
        guard let sessionID = try await agentModeVM.mcpResolveSessionID(reference: sessionReference, workspace: workspace) else {
            throw Self.notFound(sessionReference)
        }
        try await AgentSessionTargetOperationGuard.require(
            operation: .manageStop,
            caller: operationCaller(metadata: metadata, targetWindow: targetWindow),
            sessionID: sessionID,
            reference: sessionReference,
            agentModeVM: agentModeVM,
            workspace: workspace
        )

        guard let session = try await agentModeVM.mcpSettledLiveSessionForStop(sessionID: sessionID) else {
            throw Self.notLive(sessionReference)
        }
        let stopState = await AgentSessionMCPBridge.sessionStopState(session)
        if stopState.wasActive {
            await agentModeVM.cancelAgentRun(tabID: stopState.tabID, completion: .terminalPublished)
            await Task.yield()
        }

        let tabName = targetWindow.workspaceManager.composeTab(with: stopState.tabID)?.name ?? "Agent Session"
        return await AgentSessionMCPBridge.stopReplyAsync(
            session,
            id: sessionID,
            name: tabName,
            wasActive: stopState.wasActive
        )
    }

    func executeCleanupSessions(args: [String: Value]) async throws -> Value {
        let metadata = await captureRequestMetadata()
        let targetWindow = try requireTargetWindow()
        guard let workspace = targetWindow.workspaceManager.activeWorkspace else {
            throw MCPError.invalidParams("No active workspace available for agent_manage.cleanup_sessions.")
        }
        let agentModeVM = targetWindow.agentModeViewModel

        let requestedIDs = try Self.cleanupSessionIDs(args)

        // Collection operations authorize every target before any mutation or data return, so a
        // partially applied cleanup can never leak that one of the requested UUIDs exists.
        let cleanupCaller = await operationCaller(metadata: metadata, targetWindow: targetWindow)
        let deletionOrigin: AgentSessionDeletionOrigin = if case let .agentSession(callerID) = cleanupCaller {
            .agentCleanup(callerID)
        } else {
            .mcpClient()
        }
        /// Deletion is human-only unless the user explicitly enabled full access. Neither spawn
        /// provenance nor an ordinary scope/link can supply this exception. Check before lookup.
        func requireCurrentCleanupAuthority(for sessionID: UUID) async throws {
            let currentMetadata = await captureRequestMetadata()
            let currentCaller = await operationCaller(metadata: currentMetadata, targetWindow: targetWindow)
            try cleanupDependencies.checkCancellation()
            guard currentCaller == cleanupCaller,
                  currentMetadata.connectionID == metadata.connectionID,
                  targetWindow.workspaceManager.activeWorkspace?.id == workspace.id
            else { throw CleanupAuthorityFailure(subreason: "caller_or_workspace_changed") }
            switch currentCaller {
            case .administrativePrincipal: return
            case .unresolvedAgentRun:
                throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
            case let .agentSession(callerID):
                guard sessionID != callerID else { throw CleanupAuthorityFailure(subreason: "self_target") }
                guard await AgentSessionMCPBridge.authorizesAgentCleanup(
                    caller: currentCaller, targetSessionID: sessionID
                ) else {
                    throw CleanupAuthorityFailure(subreason: "human_only_operation")
                }
                guard metadata.connectionID != nil else {
                    throw CleanupAuthorityFailure(subreason: "caller_routing_unresolved")
                }
            }
        }
        /// Re-prove agent authority at disk commit, after admission/writer draining can suspend.
        func destructiveCommitFence(for sessionID: UUID) -> (@Sendable () async -> Bool)? {
            guard case .agentSession = cleanupCaller else { return nil }
            return { @MainActor in
                do {
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    return true
                } catch {
                    return false
                }
            }
        }
        /// Target fence AFTER the final authority hop. In particular, the tab named
        /// before that hop must not have rebound to another session (possibly the caller itself).
        func requireInactiveCleanupTarget(_ sessionID: UUID, openTabID: UUID? = nil) async throws {
            let openTabSession: AgentTabSession?
            if let openTabID {
                guard targetWindow.workspaceManager.modelRoutingTab(workspaceID: workspace.id, tabID: openTabID)?.activeAgentSessionID == sessionID
                else { throw CleanupAuthorityFailure(subreason: "target_binding_changed") }
                openTabSession = agentModeVM.sessions[openTabID]
            } else {
                openTabSession = nil
            }
            let live: AgentModeViewModel.TabSession?
            do { live = try agentModeVM.authoritativeLiveSession(for: sessionID) }
            catch { throw CleanupAuthorityFailure(subreason: "target_state_unresolved") }
            try await AgentSessionMCPBridge.requireInactiveCleanupTargetSession(
                sessionID: sessionID,
                workspaceID: workspace.id,
                localScope: agentModeVM.runtimeSessionStore,
                openTabSession: openTabSession,
                localLiveSession: live
            )
        }
        var cancelledBeforeLookup = false
        do {
            for sessionID in requestedIDs {
                try await requireCurrentCleanupAuthority(for: sessionID)
            }
        } catch let failure as CleanupAuthorityFailure {
            let callerID: UUID? = if case let .agentSession(id) = cleanupCaller { id } else { nil }
            return AgentManageCleanupDiagnostics.preflightRefused(
                reason: failure.subreason, requestedIDs: requestedIDs, callerID: callerID
            )
        } catch is CancellationError {
            cancelledBeforeLookup = true
        }

        #if DEBUG
            let cleanupStartMS = perfRecorder.timestampMSIfEnabled()
            var debugOpenDeletedCount = 0
            var debugPersistedDeletedCount = 0
        #endif
        var deletedSessions: [[String: Value]] = []
        var skippedSessions: [[String: Value]] = []
        var unprocessedSessions: [[String: Value]] = []
        var wasCancelled = false

        for (index, sessionID) in requestedIDs.enumerated() {
            do {
                if cancelledBeforeLookup { throw CancellationError() }
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_processing")
                    ]
                }

                break
            }

            let candidate: CleanupSessionCandidate?
            do {
                let localLiveSession = try agentModeVM.authoritativeLiveSession(for: sessionID)
                if let liveInfo = try await AgentSessionMCPBridge.cleanupLiveCandidateInfo(
                    sessionID: sessionID,
                    workspaceID: workspace.id,
                    localScope: agentModeVM.runtimeSessionStore,
                    localLiveSession: localLiveSession
                ) {
                    let name: String = if liveInfo.isLocalLive {
                        liveInfo.tabID.flatMap { targetWindow.workspaceManager.composeTab(with: $0)?.name } ?? "Agent Session"
                    } else {
                        liveInfo.canonicalDisplayName ?? "Agent Session"
                    }
                    candidate = CleanupSessionCandidate(
                        sessionID: sessionID,
                        name: name,
                        tabID: liveInfo.tabID,
                        isLive: true,
                        isMCPOriginated: liveInfo.isMCPOriginated,
                        runStateRaw: liveInfo.runStateRaw,
                        isEffectivelyActive: liveInfo.isEffectivelyActive
                    )
                } else {
                    #if DEBUG
                        let persistedLoadStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let meta = try await cleanupDependencies.loadPersistedMetadata(sessionID, workspace)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.loadPersistedMeta",
                            startMS: persistedLoadStartMS,
                            fields: [
                                "workspaceID": workspace.id.uuidString,
                                "sessionID": sessionID.uuidString,
                                "found": String(meta != nil)
                            ]
                        )
                    #endif
                    if let meta {
                        let runState = meta.lastRunState.flatMap(AgentSessionRunState.init(rawValue:))
                        let runActive = await Self.cleanupRunIsActive(sessionID: sessionID)
                        candidate = CleanupSessionCandidate(
                            sessionID: sessionID,
                            name: meta.name,
                            tabID: meta.composeTabID,
                            isLive: false,
                            isMCPOriginated: meta.isMCPOriginated,
                            runStateRaw: meta.lastRunState,
                            isEffectivelyActive: runActive || runState?.isActive == true
                        )
                    } else {
                        candidate = nil
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            } catch {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("resolution_failed"),
                    "message": .string(error.localizedDescription)
                ])

                continue
            }

            do {
                try cleanupDependencies.checkCancellation()
            } catch is CancellationError {
                wasCancelled = true
                let remainingIDs = requestedIDs[index...]
                unprocessedSessions = remainingIDs.map { remainingID in
                    [
                        "session_id": .string(remainingID.uuidString),
                        "reason": .string("cancelled_before_mutation")
                    ]
                }

                break
            }

            do {
                try await requireCurrentCleanupAuthority(for: sessionID)
            } catch let failure as CleanupAuthorityFailure {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "reason": .string(failure.subreason)
                ])
                continue
            } catch is CancellationError {
                wasCancelled = true
                unprocessedSessions = requestedIDs[index...].map {
                    ["session_id": .string($0.uuidString), "reason": .string("cancelled_before_mutation")]
                }
                break
            }

            guard let candidate else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string("Unknown"),
                    "reason": .string("already_absent")
                ])
                continue
            }

            let permitsUnoriginatedDelete: Bool = if candidate.isMCPOriginated {
                true
            } else {
                await AgentSessionMCPBridge.permitsAgentDeletingUnoriginatedSessions(caller: cleanupCaller)
            }
            guard permitsUnoriginatedDelete else {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("not_mcp_originated")
                ])
                continue
            }

            if candidate.isEffectivelyActive {
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("skipped_active")
                ])
                continue
            }

            var usedOpenTabAuthority = false
            var mutationStarted = false
            var durableDeletionCommitted = false
            var providerCleanupOutcome: ProviderConversationCleanupOutcome?
            // Bracket injectable deletion dependencies too; duplicate commit cannot reopen a tombstone.
            var deletionAttempt: AgentSessionDeletionRegistry.AttemptToken?
            do {
                let isLoaded = try await AgentSessionMCPBridge.cleanupWriterIsLoaded(sessionID: sessionID, workspaceID: workspace.id)
                var persistedSession = isLoaded ? nil : try await cleanupDependencies.loadPersistedSession(sessionID, workspace)
                let attempt = try await Self.beginCleanup(sessionID, in: workspace, saved: persistedSession, origin: deletionOrigin)
                deletionAttempt = attempt
                let openTabID: UUID?
                if let tabID = candidate.tabID,
                   targetWindow.workspaceManager.activeWorkspace?.id == workspace.id,
                   workspace.composeTabs.contains(where: { $0.id == tabID })
                {
                    let liveSessionID = await AgentSessionMCPBridge.sessionActiveAgentSessionID(agentModeVM.sessions[tabID])
                    let liveBindingMatches = liveSessionID == sessionID
                    let hasDifferentLiveBinding = liveSessionID != nil && liveSessionID != sessionID
                    let workspaceBindingMatches = targetWindow.workspaceManager.activeAgentSessionID(
                        forTabID: tabID,
                        inWorkspaceID: workspace.id
                    ) == sessionID
                    openTabID = !hasDifferentLiveBinding && (liveBindingMatches || workspaceBindingMatches) ? tabID : nil
                } else {
                    openTabID = nil
                }
                if let openTabID {
                    usedOpenTabAuthority = true
                    #if DEBUG
                        let deleteOpenStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try await requireInactiveCleanupTarget(sessionID, openTabID: openTabID)
                    mutationStarted = true
                    providerCleanupOutcome = try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deleteOpenSession(agentModeVM, openTabID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deleteOpen",
                            startMS: deleteOpenStartMS,
                            tabID: openTabID,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "tabID": openTabID.uuidString
                            ]
                        )
                    #endif
                    #if DEBUG
                        debugOpenDeletedCount += 1
                    #endif
                } else {
                    if isLoaded { persistedSession = try await cleanupDependencies.loadPersistedSession(sessionID, workspace) }
                    try cleanupDependencies.checkCancellation()
                    #if DEBUG
                        let deletePersistedStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    try await requireCurrentCleanupAuthority(for: sessionID)
                    try await requireInactiveCleanupTarget(sessionID)
                    if await Self.cleanupRunIsActive(sessionID: sessionID) {
                        throw CleanupAuthorityFailure(subreason: "skipped_active")
                    }
                    mutationStarted = true
                    try await AgentSessionDataService.destructiveCommitFence.withValue(destructiveCommitFence(for: sessionID)) {
                        try await AgentSessionDeletionOrigin.currentTaskLocal.withValue(deletionOrigin) {
                            try await cleanupDependencies.deletePersistedSession(sessionID, workspace)
                        }
                    }
                    durableDeletionCommitted = true
                    await AgentSessionDurableDeletionReporter.didCommitDurableDeletion(attempt)
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.deletePersisted",
                            startMS: deletePersistedStartMS,
                            fields: ["sessionID": sessionID.uuidString]
                        )
                        debugPersistedDeletedCount += 1
                    #endif
                    #if DEBUG
                        let finalizeStartMS = perfRecorder.timestampMSIfEnabled()
                    #endif
                    let affectedTabCount = await cleanupDependencies.finalizePersistedReferences(
                        agentModeVM,
                        sessionID,
                        workspace.id
                    )
                    #if DEBUG
                        perfRecorder.durationEvent(
                            "cleanup.sessions.finalize",
                            startMS: finalizeStartMS,
                            fields: [
                                "sessionID": sessionID.uuidString,
                                "knownTabCount": "0",
                                "affectedTabCount": String(affectedTabCount)
                            ]
                        )
                    #endif
                    if let persistedSession {
                        providerCleanupOutcome = await agentModeVM.cleanupProviderConversationForPersistedAgentSession(persistedSession)
                    }
                }
                var cancelledAfterCommittedDeletion = providerCleanupOutcome?.isCancelled == true
                if !cancelledAfterCommittedDeletion {
                    do {
                        try cleanupDependencies.checkCancellation()
                    } catch is CancellationError {
                        cancelledAfterCommittedDeletion = true
                    }
                }
                var deletedSession: [String: Value] = [
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "durable": .bool(true)
                ]
                if let providerCleanupOutcome {
                    var cleanupObject: [String: Value] = [
                        "status": .string(providerCleanupOutcome.status)
                    ]
                    if let message = providerCleanupOutcome.message {
                        cleanupObject["message"] = .string(message)
                    }
                    deletedSession["provider_cleanup"] = .object(cleanupObject)
                }
                deletedSessions.append(deletedSession)
                if cancelledAfterCommittedDeletion {
                    wasCancelled = true
                    let remainingIDs = requestedIDs.dropFirst(index + 1)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }

                    break
                }
            } catch let failure as CleanupAuthorityFailure {
                if let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString), "name": .string(candidate.name), "reason": .string(failure.subreason)
                ])
            } catch is AgentSessionDestructiveCommitRefused {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append(AgentManageCleanupDiagnostics.commitRefusedItem(sessionID: sessionID, name: candidate.name))
            } catch let error as AgentSessionDeletionRegistry.AdmissionError {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                skippedSessions.append([
                    "session_id": .string(sessionID.uuidString),
                    "name": .string(candidate.name),
                    "reason": .string("scope_persistence_unavailable"),
                    "message": .string(error.localizedDescription),
                    "durable": .bool(false)
                ])

            } catch is CancellationError {
                wasCancelled = true
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                let remainingIDs = requestedIDs.dropFirst(index + 1)
                if durableDeletionCommitted {
                    var deletedSession: [String: Value] = [
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "durable": .bool(true)
                    ]
                    if let providerCleanupOutcome {
                        var cleanupObject: [String: Value] = [
                            "status": .string(providerCleanupOutcome.status)
                        ]
                        if let message = providerCleanupOutcome.message {
                            cleanupObject["message"] = .string(message)
                        }
                        deletedSession["provider_cleanup"] = .object(cleanupObject)
                    }
                    deletedSessions.append(deletedSession)
                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_committed_deletion")
                        ]
                    }
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("mutation_cancelled"),
                        "durable": .bool(false),
                        "mutation_started": .bool(true)
                    ])

                    unprocessedSessions = remainingIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_after_mutation_started")
                        ]
                    }
                } else {
                    let unprocessedIDs = [sessionID] + remainingIDs
                    unprocessedSessions = unprocessedIDs.map { remainingID in
                        [
                            "session_id": .string(remainingID.uuidString),
                            "reason": .string("cancelled_before_mutation")
                        ]
                    }
                }

                break
            } catch {
                if !durableDeletionCommitted, let deletionAttempt {
                    await AgentSessionDurableDeletionReporter.didFailDurableDeletion(deletionAttempt)
                }
                if durableDeletionCommitted {
                    deletedSessions.append([
                        "session_id": .string(sessionID.uuidString), "name": .string(candidate.name),
                        "durable": .bool(true), "reason": .string("local_cleanup_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else if usedOpenTabAuthority {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription),
                        "durable": .bool(false),
                        "local_cleanup_completed": .bool(false)
                    ])
                } else if mutationStarted {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("delete_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                } else {
                    skippedSessions.append([
                        "session_id": .string(sessionID.uuidString),
                        "name": .string(candidate.name),
                        "reason": .string("resolution_failed"),
                        "message": .string(error.localizedDescription)
                    ])
                }
            }
        }

        #if DEBUG
            perfRecorder.durationEvent(
                "cleanup.sessions.execute",
                startMS: cleanupStartMS,
                fields: [
                    "requested": String(requestedIDs.count),
                    "validRequested": String(requestedIDs.count),
                    "deleted": String(deletedSessions.count),
                    "skipped": String(skippedSessions.count),
                    "unprocessed": String(unprocessedSessions.count),
                    "cancelled": String(wasCancelled),
                    "openDeleted": String(debugOpenDeletedCount),
                    "persistedDeleted": String(debugPersistedDeletedCount)
                ]
            )
        #endif
        return AgentManageCleanupDiagnostics.response(
            deletedSessions: deletedSessions, skippedSessions: skippedSessions,
            unprocessedSessions: unprocessedSessions, requestedIDs: requestedIDs, wasCancelled: wasCancelled
        )
    }

    struct CleanupAuthorityFailure: Error {
        let subreason: String
    }

    /// Shared by get_log and extract_handoff, after authorization. An ended load task
    /// can also mean missing, interrupted or failed. Only the original ready writer can export.
    func resolveTranscript(
        reference: String,
        workspace: WorkspaceModel,
        targetWindow: WindowState,
        agentModeVM: AgentModeViewModel
    ) async throws -> HandoffSessionInfo {
        let normalizedReference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let referenceUUID = UUID(uuidString: normalizedReference) else {
            throw Self.notFound(reference)
        }
        let manager = targetWindow.workspaceManager
        func currentWriter() async throws -> AgentSessionMCPBridge.TranscriptWriterResolution {
            guard manager.activeWorkspaceID == workspace.id else {
                throw MCPError.invalidParams("The active workspace changed while resolving the session.")
            }
            let local = try agentModeVM.authoritativeLiveSession(for: referenceUUID)
            let resolved = await AgentSessionMCPBridge.resolveTranscriptWriter(
                sessionID: referenceUUID,
                workspaceID: workspace.id,
                localScope: agentModeVM.runtimeSessionStore,
                localSession: local
            )
            let expectedWorkspaceID: UUID
            let writerTabID: UUID?
            switch resolved {
            case let .local(_, identity, tabID, _), let .detached(_, identity, tabID, _, _):
                expectedWorkspaceID = identity.workspaceID
                writerTabID = tabID
            case .none:
                expectedWorkspaceID = workspace.id
                writerTabID = nil
            case .ambiguous:
                throw agentModeVM.ambiguousAgentSessionError()
            case .unavailable:
                throw MCPError.invalidParams("The session has no available writer in this window.")
            }

            // The local binding census collapses equal IDs. Count physical claims as well,
            // including duplicate copies of the same tab/session pair and stashed tabs.
            let claims = manager.sessionCarriers(sessionIDs: [referenceUUID])
            if let owner = claims.first {
                guard claims.count == 1, owner.workspaceID == expectedWorkspaceID,
                      manager.composeTabCarrierWorkspace(workspaceID: owner.workspaceID) != nil,
                      manager.uniqueSessionCarrier(tabID: owner.tab.id) != nil,
                      writerTabID == nil || writerTabID == owner.tab.id
                else { throw agentModeVM.ambiguousAgentSessionError() }
            } else if local != nil {
                throw MCPError.invalidParams("The session no longer owns its tab.")
            }
            return resolved
        }

        switch try await currentWriter() {
        case let .local(writer, identity, tabID, session):
            let hydrated = await agentModeVM.ensureSessionReady(tabID: tabID, expectedWorkspaceID: workspace.id)
            guard hydrated === session,
                  case let .local(_, currentIdentity, _, _) = try await currentWriter(),
                  currentIdentity == identity
            else {
                throw MCPError.invalidParams("The session changed while loading its transcript.")
            }
            let liveName = manager.modelRoutingTab(workspaceID: workspace.id, tabID: tabID)?.name
                ?? agentModeVM.sessionIndex[referenceUUID]?.name
                ?? "Agent Session"
            let exported = try await AgentSessionMCPBridge.extractLiveTranscript(writer: writer)
            return HandoffSessionInfo(
                sessionID: referenceUUID,
                parentSessionID: exported.parentSessionID,
                name: liveName,
                transcript: exported.transcript,
                sourceTabID: exported.tabID,
                sourceTabName: liveName,
                sourceAgentName: exported.selectedAgent.displayName,
                sourceModelName: agentModeVM.modelDisplayName(
                    rawModel: exported.selectedModelRaw,
                    agentKind: exported.selectedAgent
                ),
                isLive: true
            )
        case let .detached(writer, _, _, _, displayName):
            let exported = try await AgentSessionMCPBridge.extractLiveTranscript(writer: writer)
            return HandoffSessionInfo(
                sessionID: referenceUUID,
                parentSessionID: exported.parentSessionID,
                name: displayName,
                transcript: exported.transcript,
                sourceTabID: nil,
                sourceTabName: displayName,
                sourceAgentName: exported.selectedAgent.displayName,
                sourceModelName: agentModeVM.modelDisplayName(
                    rawModel: exported.selectedModelRaw,
                    agentKind: exported.selectedAgent
                ),
                isLive: true
            )
        case .none:
            break
        case .ambiguous, .unavailable:
            throw MCPError.invalidParams("The session has no available writer in this window.")
        }

        guard let persisted = try await AgentSessionDataService.shared.readSavedConversationProjection(id: referenceUUID, for: workspace) else {
            throw Self.notFound(reference)
        }
        guard case .none = try await currentWriter() else {
            throw MCPError.invalidParams("The session became live while loading its saved transcript.")
        }
        return Self.savedChat(
            persisted, tabName: persisted.composeTabID.flatMap { manager.modelRoutingTab(workspaceID: workspace.id, tabID: $0)?.name }
        ) { agentModeVM.modelDisplayName(rawModel: $0, agentKind: $1) }
    }

    // MARK: - Delegated helpers (via AgentMCPToolHelpers)

    func requireNonEmptyString(_ value: Value?, name: String) throws -> String {
        try AgentMCPToolHelpers.requireNonEmptyString(value, name: name)
    }

    func normalizedString(_ value: Value?) -> String? {
        AgentMCPToolHelpers.normalizedString(value)
    }
}
