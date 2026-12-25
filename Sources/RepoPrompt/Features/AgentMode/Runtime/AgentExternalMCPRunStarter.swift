import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime

@MainActor
enum AgentExternalMCPRunStarter {
    struct StartOutcome: Equatable {
        let snapshot: AgentRunMCPSnapshot
        let delivery: AgentModeViewModel.MCPInstructionDispatch
    }

    /// The caller supplies the originally admitted runtime and its producer-specific adapters.
    /// The pending-start fence and configured-save/dispatch ordering cannot vary by presenter.
    struct PendingStartActions {
        let ownerIsCurrent: @MainActor () -> Bool
        let configure: @MainActor () async throws -> Void
        let prepareRequestBinding: @MainActor () async throws -> Void
        let commitConfiguration: @MainActor () async throws -> Void
        let dispatch: @MainActor (_ requirePendingStart: @escaping @MainActor () throws -> Void) async throws -> AgentModeViewModel.MCPInstructionDispatch
        let snapshot: @MainActor () async -> AgentRunMCPSnapshot
        var requireAuthority: @MainActor () throws -> Void = {}
    }

    static func finishPendingStart(
        sessionID: UUID, tabID: UUID, session: AgentTabSession?, ownedActivation: AgentMCPControlContext,
        originalStopFence: AgentRunStartStopFence? = nil, expiry: AgentRunStartExpiry?, actions: PendingStartActions
    ) async throws -> StartOutcome {
        if let expiry {
            try await MainActor.run { try expiry.recordActivation(sessionID: sessionID, tabID: tabID) }
        }
        guard let session, session.activeAgentSessionID == sessionID,
              session.mcpControlContext == ownedActivation, session.mcpFollowUpRunPending
        else {
            throw MCPError.invalidParams("The pending agent start was withdrawn or replaced during activation.")
        }
        let stop = originalStopFence ?? AgentRunStartStopFence(session: session)
        let requirePendingStart: @MainActor () throws -> Void = {
            try actions.requireAuthority()
            guard actions.ownerIsCurrent(), session.activeAgentSessionID == sessionID,
                  session.mcpControlContext == ownedActivation, stop.permitsStart(of: session)
            else {
                throw MCPError.invalidParams("The pending agent start was withdrawn or replaced before dispatch.")
            }
        }
        try actions.requireAuthority()
        try await actions.configure()
        try await actions.prepareRequestBinding()
        try Task.checkCancellation()
        try requirePendingStart()
        if let expiry {
            let expiredError: Error? = await MainActor.run {
                expiry.expiredBeforeActivation ? expiry.timeoutError : nil
            }
            if let expiredError { throw expiredError }
        }
        try await actions.commitConfiguration()
        try Task.checkCancellation()
        try requirePendingStart()
        let delivery = try await actions.dispatch(requirePendingStart)
        return await .init(snapshot: actions.snapshot(), delivery: delivery)
    }

    typealias RequestMetadata = MCPRequestMetadata
    typealias BindCurrentRequestToTab = @MainActor (_ tabID: UUID, _ metadata: MCPRequestMetadata, _ startExpiry: AgentRunStartExpiry?) async throws -> Void
    typealias DispatchInstruction = @MainActor (
        _ sessionID: UUID,
        _ tabID: UUID,
        _ message: String,
        _ workflow: AgentWorkflowDefinition?,
        _ agentModeVM: AgentModeViewModel
    ) async throws -> AgentModeViewModel.MCPInstructionDispatch

    private enum RequestBindingDisposition {
        case preserveCallerBinding
        case applyRequestBindingPolicy(BindCurrentRequestToTab)
    }

    /// Extracts a reasoning effort suffix from a model string if present.
    /// Supports Codex variants such as "gpt-5.4-high" and Claude variants such as
    /// "claude-opus-5-5:low" without changing the model selection.
    /// The model string is passed through unchanged (preserving service tier and other modifiers);
    /// only the effort is extracted separately.
    nonisolated static func extractReasoningEffort(from modelRaw: String?) -> (model: String?, effort: String?) {
        guard let modelRaw, !modelRaw.isEmpty else { return (modelRaw, nil) }
        let specifier = CodexModelSpecifier(raw: modelRaw)
        if let effort = specifier.reasoningEffort {
            return (modelRaw, effort.rawValue)
        }
        if let effort = ClaudeModelSpecifier(raw: modelRaw).explicitEffortLevel {
            return (modelRaw, effort.rawValue)
        }
        return (modelRaw, nil)
    }

    static func startPreservingCallerBinding(
        target: AgentModeViewModel.MCPSessionTarget,
        message: String,
        metadata: MCPRequestMetadata,
        agentModeVM: AgentModeViewModel,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String? = nil,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        workflow: AgentWorkflowDefinition? = nil,
        expectedParentSessionID: UUID? = nil,
        oracleReviewSource: AgentRunOracleReviewSource? = nil,
        dispatchInstruction: DispatchInstruction? = nil,
        startExpiry: AgentRunStartExpiry? = nil,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: AgentModeViewModel.MCPWorkspaceTargetAuthority? = nil
    ) async throws -> StartOutcome {
        try await startWithBindingDisposition(
            target: target,
            message: message,
            metadata: metadata,
            bindingDisposition: .preserveCallerBinding,
            agentModeVM: agentModeVM,
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            taskLabelKind: taskLabelKind,
            workflow: workflow,
            expectedParentSessionID: expectedParentSessionID,
            oracleReviewSource: oracleReviewSource,
            dispatchInstruction: dispatchInstruction,
            startExpiry: startExpiry,
            remoteAttachments: remoteAttachments,
            remoteInterviewFirst: remoteInterviewFirst,
            validateDispatch: validateDispatch,
            workspaceAuthority: workspaceAuthority
        )
    }

    static func startApplyingRequestBindingPolicy(
        target: AgentModeViewModel.MCPSessionTarget,
        message: String,
        metadata: MCPRequestMetadata,
        bindCurrentRequestToTab: @escaping BindCurrentRequestToTab,
        agentModeVM: AgentModeViewModel,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String? = nil,
        taskLabelKind: AgentModelCatalog.TaskLabelKind? = nil,
        workflow: AgentWorkflowDefinition? = nil,
        expectedParentSessionID: UUID? = nil,
        oracleReviewSource: AgentRunOracleReviewSource? = nil,
        dispatchInstruction: DispatchInstruction? = nil,
        startExpiry: AgentRunStartExpiry? = nil
    ) async throws -> StartOutcome {
        try await startWithBindingDisposition(
            target: target,
            message: message,
            metadata: metadata,
            bindingDisposition: .applyRequestBindingPolicy(bindCurrentRequestToTab),
            agentModeVM: agentModeVM,
            agentRaw: agentRaw,
            modelRaw: modelRaw,
            reasoningEffortRaw: reasoningEffortRaw,
            taskLabelKind: taskLabelKind,
            workflow: workflow,
            expectedParentSessionID: expectedParentSessionID,
            oracleReviewSource: oracleReviewSource,
            dispatchInstruction: dispatchInstruction,
            startExpiry: startExpiry
        )
    }

    private static func startWithBindingDisposition(
        target: AgentModeViewModel.MCPSessionTarget,
        message: String,
        metadata: MCPRequestMetadata,
        bindingDisposition: RequestBindingDisposition,
        agentModeVM: AgentModeViewModel,
        agentRaw: String?,
        modelRaw: String?,
        reasoningEffortRaw: String?,
        taskLabelKind: AgentModelCatalog.TaskLabelKind?,
        workflow: AgentWorkflowDefinition?,
        expectedParentSessionID: UUID?,
        oracleReviewSource: AgentRunOracleReviewSource?,
        dispatchInstruction: DispatchInstruction?,
        startExpiry: AgentRunStartExpiry?,
        remoteAttachments: [AgentFileAttachment]? = nil,
        remoteInterviewFirst: Bool? = nil,
        validateDispatch: (@MainActor () throws -> Void)? = nil,
        workspaceAuthority: AgentModeViewModel.MCPWorkspaceTargetAuthority? = nil
    ) async throws -> StartOutcome {
        let resolvedModel: String?
        let resolvedEffort: String?
        if let reasoningEffortRaw {
            resolvedModel = modelRaw
            resolvedEffort = reasoningEffortRaw
        } else {
            let extracted = extractReasoningEffort(from: modelRaw)
            resolvedModel = extracted.model
            resolvedEffort = extracted.effort
        }
        guard let sessionID = target.sessionID else {
            throw MCPError.internalError("Failed to resolve target agent session ID.")
        }
        #if DEBUG
            agentModeVM.perfRecorder.event("mcp.routing.externalRunStarterActivate", tabID: target.tabID, fields: [
                "sessionID": sessionID.uuidString,
                "connectionID": metadata.connectionID?.uuidString ?? "nil",
                "clientName": metadata.clientName ?? "nil",
                "windowID": metadata.windowID.map(String.init) ?? "nil",
                "taskLabel": taskLabelKind?.rawValue ?? "nil",
                "agent": agentRaw ?? "nil",
                "model": resolvedModel ?? "nil",
                "workflowID": workflow?.id ?? "nil",
                "workflowName": workflow?.displayName ?? "nil"
            ])
        #endif
        let runtimeHost = await MainActor.run { agentModeVM.runtimeHost }
        func requireWorkspaceAuthoritySync() throws {
            try validateDispatch?()
            let parent = runtimeHost.scope.sessions[target.tabID]?.parentSessionID ?? expectedParentSessionID
            if case let .unavailable(reason) = W25WorkflowAvailability.currentSync(
                workflow, routeToolSupport: runtimeHost.effectiveWorkflowRouteToolSupport,
                sessionPolicy: .init(taskLabelKind: taskLabelKind, isParented: parent != nil, isMCPControlled: true)
            ) {
                throw MCPError.invalidRequest(reason.message)
            }
            if let workspaceAuthority, Thread.isMainThread {
                try MainActor.assumeIsolated {
                    try agentModeVM.requireCurrentMCPWorkspaceTarget(
                        workspaceAuthority.target,
                        expectedWorkspaceID: workspaceAuthority.expectedWorkspaceID,
                        allowMatchingControlledSession: workspaceAuthority.allowMatchingControlledSession
                    )
                }
            }
        }
        func requireWorkspaceAuthorityAsync() async throws {
            try validateDispatch?()
            let currentSession = await MainActor.run { agentModeVM.session(for: target.tabID, createIfNeeded: false) }
            let parent = currentSession?.parentSessionID ?? expectedParentSessionID
            if case let .unavailable(reason) = await W25WorkflowAvailability.current(
                workflow, routeToolSupport: runtimeHost.effectiveWorkflowRouteToolSupport,
                sessionPolicy: .init(taskLabelKind: taskLabelKind, isParented: parent != nil, isMCPControlled: true)
            ) {
                throw MCPError.invalidRequest(reason.message)
            }
            if let workspaceAuthority {
                try await MainActor.run {
                    try agentModeVM.requireCurrentMCPWorkspaceTarget(
                        workspaceAuthority.target,
                        expectedWorkspaceID: workspaceAuthority.expectedWorkspaceID,
                        allowMatchingControlledSession: workspaceAuthority.allowMatchingControlledSession
                    )
                }
            }
        }
        // A fresh target remains creation-owned through control, model and request setup.
        // Only the complete initial configuration may cross the first durable-save boundary.
        let ownedActivation: AgentModeViewModel.AgentMCPControlContext
        do {
            try await requireWorkspaceAuthorityAsync()
            ownedActivation = try await agentModeVM.mcpActivateControlContext(
                forTabID: target.tabID,
                sessionID: sessionID,
                originatingConnectionID: metadata.connectionID,
                taskLabelKind: taskLabelKind,
                startPending: true,
                // A run in a chat that was already there doesn't make it the app's to delete.
                markSessionAsMCPOriginated: target.origin != .existingSession,
                creationHandle: target.creationHandle
            )
        } catch {
            // Activation owns rollback of its registration. Do not tear down a different
            // context if this attempt failed before returning an owned activation.
            await MainActor.run {
                agentModeVM.failSessionCreation(
                    target.creationHandle,
                    message: "This session did not finish preparing its first run. Create a new session."
                )
            }
            throw error
        }

        // All failures after activation may clean up only this exact inactive producer.
        let activatedSession = await MainActor.run { agentModeVM.session(for: target.tabID, createIfNeeded: false) }
        do {
            let outcome = try await finishPendingStart(
                sessionID: sessionID, tabID: target.tabID, session: activatedSession,
                ownedActivation: ownedActivation, expiry: startExpiry, actions: .init(
                    ownerIsCurrent: { runtimeHost.scope.sessions[target.tabID] === activatedSession },
                    configure: {
                        try await requireWorkspaceAuthorityAsync()
                        if let oracleReviewSource {
                            try await MainActor.run {
                                try agentModeVM.mcpStageAgentRunOracleReviewSource(
                                    oracleReviewSource, targetTabID: target.tabID,
                                    targetSessionID: sessionID, expectedParentSessionID: expectedParentSessionID
                                )
                            }
                        }
                        try await agentModeVM.mcpConfigureSession(
                            tabID: target.tabID, agentRaw: agentRaw, modelRaw: resolvedModel,
                            reasoningEffortRaw: resolvedEffort, requireInactiveRunState: true,
                            validateDispatch: nil, workspaceAuthority: workspaceAuthority,
                            creationHandle: target.creationHandle
                        )
                        try await requireWorkspaceAuthorityAsync()
                    }, prepareRequestBinding: {
                        switch bindingDisposition {
                        case .preserveCallerBinding:
                            #if DEBUG
                                agentModeVM.perfRecorder.event("mcp.routing.externalRunStarterPreservedCallerBinding", tabID: target.tabID, fields: [
                                    "sessionID": sessionID.uuidString,
                                    "connectionID": metadata.connectionID?.uuidString ?? "nil",
                                    "windowID": metadata.windowID.map(String.init) ?? "nil"
                                ])
                            #endif
                        case let .applyRequestBindingPolicy(bindCurrentRequestToTab):
                            try await bindCurrentRequestToTab(target.tabID, metadata, startExpiry)
                            #if DEBUG
                                agentModeVM.perfRecorder.event("mcp.routing.externalRunStarterBoundRequest", tabID: target.tabID, fields: [
                                    "sessionID": sessionID.uuidString,
                                    "connectionID": metadata.connectionID?.uuidString ?? "nil",
                                    "windowID": metadata.windowID.map(String.init) ?? "nil"
                                ])
                            #endif
                        }
                    }, commitConfiguration: {
                        try await requireWorkspaceAuthorityAsync()
                        guard await agentModeVM.commitConfiguredSessionCreation(target: target) else {
                            throw MCPError.internalError("Failed to persist the configured agent session before starting it.")
                        }
                    }, dispatch: { requirePendingStart in
                        try await requireWorkspaceAuthorityAsync()
                        try requirePendingStart()
                        if let dispatchInstruction {
                            return try await dispatchInstruction(sessionID, target.tabID, message, workflow, agentModeVM)
                        }
                        return try await agentModeVM.mcpDispatchInstruction(
                            sessionID: sessionID, text: message, allowStartingRun: true, workflow: workflow,
                            remoteAttachments: remoteAttachments,
                            remoteInterviewFirst: remoteInterviewFirst,
                            validateInitialStart: nil
                        )
                    }, snapshot: { await resolveInitialSnapshot(sessionID: sessionID, agentModeVM: agentModeVM) },
                    requireAuthority: requireWorkspaceAuthoritySync
                )
            )
            #if DEBUG
                agentModeVM.perfRecorder.event("mcp.routing.externalRunStarterDispatched", tabID: target.tabID, fields: [
                    "sessionID": sessionID.uuidString,
                    "connectionID": metadata.connectionID?.uuidString ?? "nil",
                    "snapshotStatus": outcome.snapshot.status.rawValue
                ])
            #endif
            return outcome
        } catch {
            await MainActor.run {
                agentModeVM.failSessionCreation(
                    target.creationHandle,
                    message: "This session did not finish preparing its first run. Create a new session."
                )
            }
            let currentSession = await MainActor.run { agentModeVM.session(for: target.tabID, createIfNeeded: false) }
            if let activatedSession,
               currentSession === activatedSession,
               activatedSession.mcpControlContext == ownedActivation
            {
                _ = await agentModeVM.mcpDeactivateOwnedControlContext(
                    sessionID: sessionID,
                    expectedContext: ownedActivation
                )
            }
            throw error
        }
    }

    private static func resolveInitialSnapshot(
        sessionID: UUID,
        agentModeVM: AgentModeViewModel
    ) async -> AgentRunMCPSnapshot {
        let mcpRuntime = await MainActor.run { agentModeVM.mcpRuntime }
        return await resolveInitialSnapshot(sessionID: sessionID, registration: mcpRuntime.registration(sessionID: sessionID)) { registration in
            await MainActor.run { agentModeVM.mcpSnapshot(registration: registration) }
        }
    }

    static func resolveInitialSnapshot(
        sessionID: UUID, registration: AgentRunSessionStore.Registration?,
        live: @MainActor (AgentRunSessionStore.Registration) async -> AgentRunMCPSnapshot?
    ) async -> AgentRunMCPSnapshot {
        guard let registration else { return .expired(sessionID: sessionID) }
        if let liveSnapshot = await live(registration) {
            return liveSnapshot
        }
        if let storedSnapshot = await AgentRunSessionStore.snapshot(for: registration) {
            return storedSnapshot
        }
        await Task.yield()
        if let liveSnapshot = await live(registration) {
            return liveSnapshot
        }
        if let storedSnapshot = await AgentRunSessionStore.snapshot(for: registration) {
            return storedSnapshot
        }
        return .expired(sessionID: sessionID)
    }
}
