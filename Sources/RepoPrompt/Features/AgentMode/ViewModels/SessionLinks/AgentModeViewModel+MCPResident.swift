import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

/// An exact resident binding, not a control registration or a session-link grant.
struct MCPResidentTarget {
    let session: AgentTabSession
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    /// Strong, action-scoped incarnation anchor. Absence at admission is not window loss.
    let window: WindowState?
}

extension AgentModeViewModel {
    static let mcpResidentWaitError = "App-owned sessions do not support message-and-wait. Use agent_run.steer with wait=false, agent_run.poll for status, and agent_manage.get_log for replies."
    static let mcpResidentTargetError = "The session target changed or is not ready. Resolve it again before retrying."
    static let mcpResidentBusyError = "Client task input was not submitted because the session is busy or changing. Use agent_run.poll before retrying."
    static let mcpResidentProtectedError = "Client task input was not submitted. Resolve the protected prompt in the app, then retry agent_run.steer."
    static let mcpResidentUnconfirmedError = "Client task input was recorded, but delivery was not confirmed. Check agent_manage.get_log and agent_run.poll; do not resend automatically."

    static func isMCPResidentAppOwned(_ session: TabSession) -> Bool {
        session.parentSessionID == nil && !session.isMCPOriginated && session.mcpControlContext == nil
    }

    func mcpResidentTarget(
        sessionID: UUID,
        requiringLoadedState: Bool = false,
        exactVisualWindow: WindowState? = nil,
        knownSession: TabSession? = nil
    ) throws -> MCPResidentTarget? {
        guard let session = try knownSession ?? authoritativeLiveSession(for: sessionID),
              Self.isMCPResidentAppOwned(session)
        else {
            return nil
        }
        if session.qualifiedRestorationReadiness.terminalFailure != nil
            || session.qualifiedRestorationReadiness.isCreating
            || session.qualifiedRestorationReadiness.isInterrupted
        {
            throw MCPError.invalidParams(session.restorationAdmissionFailureMessage ?? Self.mcpResidentTargetError)
        }
        if requiringLoadedState, !session.permitsBoundOperationAndSave { return nil }
        guard let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, !session.bindingTransitionInProgress,
              !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
              !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
              workspaceManager?.activeWorkspaceID == endpoint.workspaceID
        else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        return MCPResidentTarget(
            session: session,
            endpoint: endpoint,
            window: exactVisualWindow ?? WindowStatesManager.shared.window(withID: windowID)
        )
    }

    func mcpResidentTargetIsCurrent(_ target: MCPResidentTarget) -> Bool {
        // External resident access always requires an actual registered app window.
        target.window != nil && mcpActivationTargetIsCurrent(target)
    }

    typealias MCPActivationOwnership = AgentSessionMCPRuntime.ControlActivationOwnership

    private func mcpActivationTargetIsCurrent(
        _ target: MCPResidentTarget, ownership: MCPActivationOwnership = .resident
    ) -> Bool {
        // The execution endpoint names the retained host route. Resident entry points also
        // require their own physical presentation witness; neither ID can substitute for the other.
        guard !WindowStatesManager.shared.isTerminating,
              target.endpoint.windowID == runtimeHost.routeID,
              let current = try? authoritativeLiveSession(for: target.endpoint.sessionID)
        else { return false }
        let registered = WindowStatesManager.shared.window(withID: windowID)
        if let admittedWindow = target.window {
            guard registered === admittedWindow, !admittedWindow.isClosing,
                  admittedWindow.agentModeViewModel === self else { return false }
        } else if registered != nil {
            // Internal admission may start before UI registration, never against its successor.
            return false
        }
        return current === target.session && ownership.matches(current)
            && current.permitsBoundOperationAndSave
            && !AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: target.endpoint.sessionID)
            && !AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: target.endpoint.sessionID)
            && linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: current.tabID) == target.endpoint
            && workspaceManager?.activeWorkspaceID == target.endpoint.workspaceID
    }

    /// Mutation preflight only. A negative result is carried with the exact incarnation, never cached.
    func mcpPreflightResidentActivation(sessionID: UUID) async throws -> MCPResidentTarget? {
        try await mcpPreflightResidentActivation(
            sessionID: sessionID, admittedWindow: WindowStatesManager.shared.window(withID: windowID)
        )
    }

    func mcpPreflightResidentActivation(sessionID: UUID, admittedWindow: WindowState?) async throws -> MCPResidentTarget? {
        // An unloaded runtime has not established persisted origin yet. Explicit adoption may
        // hydrate it; the shared preparation/activation fences requalify before any control action.
        guard let resolved = try mcpResidentTarget(sessionID: sessionID) else { return nil }
        guard !resolved.session.isAwaitingWorkspaceAdoption else {
            throw MCPError.invalidParams(TabSession.loadingAdmissionFailureMessage)
        }
        guard resolved.session.permitsBoundOperationAndSave else { return nil }
        let target = MCPResidentTarget(session: resolved.session, endpoint: resolved.endpoint, window: admittedWindow)
        let hasLinks = await linkExecutionRuntime.agentSessionLinkHasActiveOutboundLink(target.endpoint)
        try mcpRequireResidentActivationFence(target, authoritativeHasLinks: hasLinks)
        return target
    }

    /// Membership writers withhold inventory before their authority hop. Re-reading that existing
    /// fence immediately before acting prevents a previously negative query admitting a new grant.
    func mcpRequireResidentActivationFence(
        _ target: MCPResidentTarget, authoritativeHasLinks: Bool = false,
        ownership: MCPActivationOwnership = .resident
    ) throws {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard mcpActivationTargetIsCurrent(target, ownership: ownership) else {
            throw MCPError.invalidParams(Self.mcpResidentTargetError)
        }
        try AgentSessionMCPRuntime.requireSubscriptionAccountAdmission(target.session)
        try linkExecutionRuntime.mcpRequireResidentLinkFence(target.endpoint, authoritativeHasLinks: authoritativeHasLinks)
    }

    func mcpRequireActivationOwnerFence(
        _ target: MCPResidentTarget?, session: TabSession, ownership: MCPActivationOwnership = .resident
    ) throws {
        if let target {
            guard target.session === session else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
            try mcpRequireResidentActivationFence(target, ownership: ownership)
        } else if case .installed = ownership {
            guard ownership.matches(session) else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        } else if Self.isMCPResidentAppOwned(session) {
            // A previously non-app-owned admission cannot silently capture its new owner.
            throw MCPError.invalidParams(Self.mcpResidentTargetError)
        }
    }

    /// Pure in-memory projection. Never acquires control, hydrates, clears masks or scans transcripts.
    func mcpResidentSnapshot(_ target: MCPResidentTarget) throws -> AgentRunMCPSnapshot {
        if let failure = target.session.restorationAdmissionFailureMessage {
            throw MCPError.invalidParams(failure)
        }
        guard mcpResidentTargetIsCurrent(target), target.session.permitsBoundOperationAndSave else {
            throw MCPError.invalidParams("Live status is not ready for this session binding. Retry agent_run.poll.")
        }
        return Self.mcpResidentStatusSnapshot(
            target.session, observation: runtimeSessionStore.observation, sessionID: target.endpoint.sessionID,
            title: workspaceManager?.composeTabName(with: target.session.tabID) ?? "Agent Session"
        )
    }

    /// Sanitized value-only snapshot. The exact owner is authorized by the calling surface;
    /// source text and protected interaction payloads are never projected here.
    static func mcpResidentStatusSnapshot(
        _ session: AgentTabSession, observation: AgentSessionObservationRuntime, sessionID: UUID, title: String
    ) -> AgentRunMCPSnapshot {
        // Only an idle chat's status comes from its last turn. Polling an active one must not rebuild.
        if !session.runState.isActive {
            observation.catchUpDerivedTranscriptIfNeeded(for: session, reason: .liveMutation)
        }
        let state = Self.statusProjection(for: session).status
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
            sessionID: sessionID, runID: session.runID, tabID: session.tabID,
            sessionName: title,
            agentRaw: session.selectedAgent.rawValue, agentDisplayName: session.selectedAgent.displayName,
            modelRaw: session.selectedModelRaw, reasoningEffortRaw: session.selectedReasoningEffortRaw,
            modelParameterSelections: AgentSessionMCPRuntime.snapshotModelParameterSelections(for: session),
            status: status, statusText: session.runningStatusText,
            latestAssistantPreview: nil, interaction: nil,
            hookGate: session.codexHookGateAudit.map { AgentRunMCPSnapshot.HookGate(audit: $0) },
            transcriptItemCount: max(session.transcriptProjectionCounts.canonicalVisibleRowCount, session.items.count),
            updatedAt: Date(), parentSessionID: nil,
            failureReason: session.lastTerminalCommitRevision.flatMap {
                $0.expectedRunID == session.runID && $0.terminalState.mcpTerminalSnapshotStatus == status ? $0.failureReason : nil
            },
            // Availability is not published in resident memory; do not stat paths or invent it.
            worktreeBindings: [],
            appActiveWorktreeMerges: session.worktreeMergeOperations.activeWorktreeMergeSummaries,
            worktreeBindingState: .unknown
        )
    }

    func mcpResidentOverseerValue(_ target: MCPResidentTarget, hasOutboundLinks: Bool) throws -> Value {
        guard mcpResidentTargetIsCurrent(target) else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        let counts = try linkExecutionRuntime.mcpResidentLaneStateCounts(
            for: target.endpoint, hasOutboundLinks: hasOutboundLinks, props: monitorPillProps(for: target.endpoint)
        )
        let pendingAttention: Int = if let snapshot = linkExecutionRuntime.agentSessionLinkPassiveNoticesBySessionID[target.endpoint.sessionID],
                                       snapshot.observerEndpoint == target.endpoint
        {
            snapshot.attentionRequests.count
        } else {
            0
        }
        return Self.mcpResidentOverseerValue(
            session: target.session, endpoint: target.endpoint, counts: counts, pendingAttentionCount: pendingAttention
        )
    }

    static func mcpResidentOverseerValue(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        counts: (idle: Int, running: Int, awaitingUser: Int, unavailable: Int),
        pendingAttentionCount: Int? = nil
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
            "status": .string(statusProjection(for: session).status.rawValue),
            "context": AgentSessionLinkResponseRenderer.contextLoadValue(observationContextLoad(for: session)),
            "lane_count": .int(counts.idle + counts.running + counts.awaitingUser + counts.unavailable),
            "lane_states": .object([
                "idle": .int(counts.idle), "running": .int(counts.running),
                "awaiting_user": .int(counts.awaitingUser), "unavailable": .int(counts.unavailable)
            ]),
            "pending_attention": .int(pendingAttention)
        ])
    }

    nonisolated static func mcpResidentTaskFrame(_ text: String) -> String {
        AgentMCPResidentTaskEnvelope.frame(text)
    }

    /// Render a retained client task as the sender wrote it. The stored and dispatched frame
    /// continues to carry its original authority boundary.
    nonisolated static func mcpResidentTaskDisplayText(
        _ text: String,
        origin: AgentUserInputOrigin?,
        attribution: AgentCrossSessionAttribution?
    ) -> String {
        AgentMCPResidentTaskEnvelope.displayText(text, origin: origin, attribution: attribution)
    }

    nonisolated static func externalClientMessageFrame(_ text: String, context: String?, connected: Bool = false) -> String {
        let body = AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(text))
        let contextFrame = if let context, !context.isEmpty {
            "<context>\n\(AgentSessionLinkMessageEnvelope.escaped(AgentSessionLinkMessageEnvelope.sanitizedBody(context)))\n</context>\n"
        } else { "" }
        let openingTag = connected
            ? "<client_message source=\"agents_map\">"
            : "<client_message source=\"local_client\" verified=\"false\">"
        return "\(openingTag)\n\(contextFrame)<message>\n\(body)\n</message>\n</client_message>"
    }

    func agentsMapResidentWriter(_ target: MCPResidentTarget) -> AgentSessionRuntimeStore.Command? {
        guard let command = linkExecutionRuntime.admit(endpoint: target.endpoint),
              command.writer.session === target.session, command.isCurrent else { return nil }
        return command
    }

    private static let residentPersistenceError = "Client task input was not dispatched because its transcript could not be saved. Check the session in the app before retrying."

    static func agentsMapProviderRefusal(
        _ provider: AgentProviderKind?
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        guard let provider,
              provider == .codexExec || provider.usesClaudeNativeRuntime || provider.acpProviderID != nil
        else { return (.busy, .notSendable) }
        return nil
    }

    func agentsMapResidentRefusal(
        _ target: MCPResidentTarget
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        AgentSessionResidentInput(runtime: linkExecutionRuntime).refusal(for: target.session)
    }

    /// The window's composer stays the admission owner for its own tabs, so a send still yields
    /// to a workspace switch or a refused activation there.
    private func residentInputContext(
        for session: TabSession, sessionID: UUID
    ) -> AgentSessionResidentInput.Context {
        .init(
            environment: { [weak self] in self?.managedInputEnvironment() },
            claimIdleTurn: { [weak self, weak session] in
                guard let self, let session,
                      let target = makeComposerSubmitTarget(tabID: session.tabID, session: session),
                      target.route == .existingAgentSession, target.expectedSourceAgentSessionID == sessionID,
                      case let .claimed(claim) = claimComposerSubmitAttempt(AgentComposerSubmitAttempt(
                          id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
                      ), requireActiveTabOwnership: false)
                else { return nil }
                return claim
            }
        )
    }

    /// No capture or borrowed link authority. Existing submission paths retain their save ordering.
    func mcpSubmitResidentTask(
        _ target: MCPResidentTarget, text: String, workflow: AgentWorkflowDefinition?,
        remoteAttachments: [AgentFileAttachment] = [],
        windowIsAvailable: @escaping @MainActor () -> Bool
    ) async throws -> MCPInstructionDispatch {
        try await submitBoundTaskInput(
            session: target.session, endpoint: target.endpoint, displayText: text,
            frame: AgentMCPResidentTaskEnvelope.frame(text), workflow: workflow,
            attachments: remoteAttachments,
            externalInputMetadata: .init(origin: .mcpResident, clientLabel: "MCP client")
        ) {
            windowIsAvailable() && self.mcpResidentTargetIsCurrent(target)
        }
    }

    /// Paired Remote can send to the exact writer even when the session has no MCP registration.
    func submitRemoteSessionMessage(
        to session: TabSession, sessionID: UUID, workspaceID: UUID, text: String,
        attachments: [AgentFileAttachment], validateDispatch: @escaping @MainActor () throws -> Void
    ) async throws -> MCPInstructionDispatch {
        try validateDispatch()
        guard let endpoint = linkExecutionRuntime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              endpoint.sessionID == sessionID, endpoint.workspaceID == workspaceID
        else { throw MCPError.invalidParams(Self.mcpResidentTargetError) }
        let frame = AgentMCPResidentTaskEnvelope.frame(text)
        return try await submitBoundTaskInput(
            session: session, endpoint: endpoint, displayText: frame, frame: frame,
            workflow: nil, attachments: attachments, externalInputMetadata: nil
        ) {
            (try? validateDispatch()) != nil && self.linkExecutionRuntime.admit(endpoint: endpoint)?.writer.session === session
        }
    }

    func agentsMapSubmitResidentTask(
        _ target: MCPResidentTarget, incarnation: AgentsMapDirectSend.Target, requestID: UUID, text: String,
        when: AgentsMapDirectSend.SubmitWhen? = nil,
        writer: AgentSessionRuntimeStore.Command,
        externalInputMetadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map"),
        windowIsCurrent: @escaping @MainActor () -> Bool
    ) async -> AgentsMapDirectSend.Response {
        await AgentSessionResidentInput(runtime: linkExecutionRuntime).submitDirectSend(
            session: target.session, endpoint: target.endpoint, incarnation: incarnation,
            requestID: requestID, text: text, when: when, writer: writer, externalInputMetadata: externalInputMetadata,
            context: residentInputContext(for: target.session, sessionID: target.endpoint.sessionID),
            targetIsCurrent: windowIsCurrent
        )
    }

    private func submitBoundTaskInput(
        session: TabSession, endpoint: DomainAgentSessionLinkEndpointIdentity, displayText: String,
        frame: String, workflow: AgentWorkflowDefinition?, attachments: [AgentFileAttachment],
        externalInputMetadata: AgentExternalInputMetadata?,
        targetIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> MCPInstructionDispatch {
        try Task.checkCancellation()
        if !attachments.isEmpty { _ = attachmentRuntime }
        let result = await AgentSessionResidentInput(runtime: linkExecutionRuntime).submit(
            session: session, endpoint: endpoint, displayText: displayText, frame: frame,
            workflow: workflow, attachments: attachments, externalInputMetadata: externalInputMetadata,
            originatingCommand: nil, context: residentInputContext(for: session, sessionID: endpoint.sessionID),
            targetIsCurrent: targetIsCurrent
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
            case .notAccepted: throw MCPError.invalidParams(Self.mcpResidentBusyError)
            case .unconfirmed: throw MCPError.invalidParams(Self.mcpResidentUnconfirmedError)
            }
        case let .idle(outcome, _):
            switch outcome {
            case let .delivered(delivery) where delivery.deliveryState == .runStarted: return .startedRun
            case .blocked(.persistenceFailed): throw MCPError.invalidParams(Self.residentPersistenceError)
            case let .blocked(failure) where failure == .providerSwitchUnconfirmed
                || failure == .providerHandoverDoesNotFit || failure == .providerHandoverNeedsReview:
                throw MCPError.invalidParams("Task input not submitted: provider switch pending. \(failure.message)")
            default: throw MCPError.invalidParams(Self.mcpResidentUnconfirmedError)
            }
        }
    }
}
