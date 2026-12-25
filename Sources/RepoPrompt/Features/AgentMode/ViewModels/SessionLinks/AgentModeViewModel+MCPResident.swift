import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

/// An exact resident binding, not a control registration or a session-link grant.
struct MCPResidentTarget: Sendable {
    let session: AgentTabSession
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    /// Strong, action-scoped incarnation anchor. Absence at admission is not window loss.
    let window: WindowState?
}

typealias W25ManagedInputEnvironmentProvider = @MainActor @Sendable () async -> AgentSessionLinkExecutionRuntime.ManagedInputEnvironment?
typealias W25ResidentIdleTurnClaimer = @MainActor @Sendable (UUID, UUID) async -> AgentSessionComposerSubmitClaim?
typealias W25ThrowingMainCheck = @MainActor @Sendable () async throws -> Void

extension AgentModeViewModel {
    nonisolated static let mcpResidentWaitError = "App-owned sessions do not support message-and-wait. Use agent_run.steer with wait=false, agent_run.poll for status, and agent_manage.get_log for replies."
    nonisolated static let mcpResidentTargetError = "The session target changed or is not ready. Resolve it again before retrying."
    nonisolated static let mcpResidentBusyError = "Client task input was not submitted because the session is busy or changing. Use agent_run.poll before retrying."
    nonisolated static let mcpResidentProtectedError = "Client task input was not submitted. Resolve the protected prompt in the app, then retry agent_run.steer."
    nonisolated static let mcpResidentUnconfirmedError = "Client task input was recorded, but delivery was not confirmed. Check agent_manage.get_log and agent_run.poll; do not resend automatically."

    @AgentSessionActor
    static func isMCPResidentAppOwned(_ session: TabSession) -> Bool {
        AgentSessionRuntimeHost.w25IsMCPResidentAppOwned(session)
    }

    func mcpResidentTarget(
        sessionID: UUID,
        requiringLoadedState: Bool = false,
        exactVisualWindow: WindowState? = nil,
        knownSession: TabSession? = nil
    ) async throws -> MCPResidentTarget? {
        guard let session = try knownSession ?? authoritativeLiveSession(for: sessionID) else {
            return nil
        }
        return try await runtimeHost.w25ResolveMCPResidentTargetSync(
            session: session,
            sessionID: sessionID,
            requiringLoadedState: requiringLoadedState,
            activeWorkspaceID: workspaceManager?.activeWorkspaceID,
            window: exactVisualWindow ?? WindowStatesManager.shared.window(withID: windowID)
        )
    }

    func mcpResidentTargetIsCurrent(_ target: MCPResidentTarget) async -> Bool {
        // External resident access always requires an actual registered app window.
        guard target.window != nil else { return false }
        return await mcpActivationTargetIsCurrent(target)
    }

    typealias MCPActivationOwnership = AgentSessionMCPRuntime.ControlActivationOwnership

    private func mcpActivationTargetIsCurrent(
        _ target: MCPResidentTarget, ownership: MCPActivationOwnership = .resident
    ) async -> Bool {
        // The execution endpoint names the retained host route. Resident entry points also
        // require their own physical presentation witness; neither ID can substitute for the other.
        guard !WindowStatesManager.shared.isTerminating,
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
        return await runtimeHost.w25ActivationTargetIsCurrentSync(
            target: target,
            currentSession: current,
            ownership: ownership,
            activeWorkspaceID: workspaceManager?.activeWorkspaceID
        )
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
        guard let resolved = try await mcpResidentTarget(sessionID: sessionID) else { return nil }
        return try await runtimeHost.w25PreflightResidentActivation(
            resolved: resolved,
            admittedWindow: admittedWindow,
            requireFence: { [self] target, hasLinks in
                try await mcpRequireResidentActivationFence(target, authoritativeHasLinks: hasLinks)
            }
        )
    }

    /// Membership writers withhold inventory before their authority hop. Re-reading that existing
    /// fence immediately before acting prevents a previously negative query admitting a new grant.
    func mcpRequireResidentActivationFence(
        _ target: MCPResidentTarget, authoritativeHasLinks: Bool = false,
        ownership: MCPActivationOwnership = .resident
    ) async throws {
        let isCurrent = await mcpActivationTargetIsCurrent(target, ownership: ownership)
        try await runtimeHost.w25RequireResidentActivationFenceSync(
            target,
            authoritativeHasLinks: authoritativeHasLinks,
            isCurrent: isCurrent
        )
    }

    func mcpRequireActivationOwnerFence(
        _ target: MCPResidentTarget?, session: TabSession, ownership: MCPActivationOwnership = .resident
    ) async throws {
        try await runtimeHost.w25RequireActivationOwnerFenceSync(
            target,
            session: session,
            ownership: ownership,
            requireFence: { [self] target in
                try await mcpRequireResidentActivationFence(target, ownership: ownership)
            }
        )
    }

    /// Pure in-memory projection. Never acquires control, hydrates, clears masks or scans transcripts.
    func mcpResidentSnapshot(_ target: MCPResidentTarget) async throws -> AgentRunMCPSnapshot {
        let isCurrent = await mcpResidentTargetIsCurrent(target)
        let title = workspaceManager?.composeTabName(with: target.endpoint.tabID) ?? "Agent Session"
        return try await runtimeHost.w25MCPResidentSnapshotSync(
            target,
            isCurrent: isCurrent,
            title: title
        )
    }

    /// Sanitized value-only snapshot. The exact owner is authorized by the calling surface;
    /// source text and protected interaction payloads are never projected here.
    @AgentSessionActor
    static func mcpResidentStatusSnapshot(
        _ session: AgentTabSession, observation: AgentSessionObservationRuntime, sessionID: UUID, title: String
    ) -> AgentRunMCPSnapshot {
        AgentSessionRuntimeHost.w25MCPResidentStatusSnapshot(
            session,
            observation: observation,
            sessionID: sessionID,
            title: title
        )
    }

    func mcpResidentOverseerValue(_ target: MCPResidentTarget, hasOutboundLinks: Bool) async throws -> Value {
        let isCurrent = await mcpResidentTargetIsCurrent(target)
        let monitorProps = monitorPillProps(for: target.endpoint)
        return try await runtimeHost.w25MCPResidentOverseerValueSync(
            target,
            isCurrent: isCurrent,
            hasOutboundLinks: hasOutboundLinks,
            monitorProps: monitorProps
        )
    }

    @AgentSessionActor
    static func mcpResidentOverseerValue(
        session: AgentTabSession, endpoint: DomainAgentSessionLinkEndpointIdentity,
        counts: (idle: Int, running: Int, awaitingUser: Int, unavailable: Int),
        pendingAttentionCount: Int? = nil
    ) -> Value {
        AgentSessionRuntimeHost.w25MCPResidentOverseerValue(
            session: session,
            endpoint: endpoint,
            counts: counts,
            pendingAttentionCount: pendingAttentionCount
        )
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

    func agentsMapResidentWriter(_ target: MCPResidentTarget) async -> AgentSessionRuntimeStore.Command? {
        await runtimeHost.w25AgentsMapResidentWriterSync(target)
    }

    nonisolated static func agentsMapProviderRefusal(
        _ provider: AgentProviderKind?
    ) -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        guard let provider,
              provider == .codexExec || provider.usesClaudeNativeRuntime || provider.acpProviderID != nil
        else { return (.busy, .notSendable) }
        return nil
    }

    func agentsMapResidentRefusal(
        _ target: MCPResidentTarget
    ) async -> (AgentsMapDirectSend.Status, AgentsMapDirectSend.Reason.Code)? {
        await runtimeHost.w25AgentsMapResidentRefusalSync(target)
    }

    /// The window's composer stays the admission owner for its own tabs, so a send still yields
    /// to a workspace switch or a refused activation there.
    private func claimResidentIdleTurn(tabID: UUID, sessionID: UUID) async -> AgentSessionComposerSubmitClaim? {
        guard let session = sessions[tabID],
              let target = makeComposerSubmitTarget(tabID: tabID, session: session),
              target.route == .existingAgentSession, target.expectedSourceAgentSessionID == sessionID,
              case let .claimed(claim) = await claimComposerSubmitAttempt(AgentComposerSubmitAttempt(
                  id: UUID(), target: target, inputRevision: 0, noticeRevision: 0, rawDraftSnapshot: ""
              ), requireActiveTabOwnership: false)
        else { return nil }
        return claim
    }

    /// No capture or borrowed link authority. Existing submission paths retain their save ordering.
    func mcpSubmitResidentTask(
        _ target: MCPResidentTarget, text: String, workflow: AgentWorkflowDefinition?,
        remoteAttachments: [AgentFileAttachment] = [],
        windowIsAvailable: @escaping @MainActor () -> Bool
    ) async throws -> MCPInstructionDispatch {
        return try await runtimeHost.w25SubmitBoundTaskInput(
            tabID: target.endpoint.tabID,
            endpoint: target.endpoint,
            displayText: text,
            frame: AgentMCPResidentTaskEnvelope.frame(text),
            workflow: workflow,
            attachments: remoteAttachments,
            externalInputMetadata: .init(origin: .mcpResident, clientLabel: "MCP client"),
            environmentProvider: { [weak self] in await self?.managedInputEnvironment() },
            claimIdleTurn: { [weak self] tabID, sessionID in
                await self?.claimResidentIdleTurn(tabID: tabID, sessionID: sessionID)
            },
            revalidateTarget: { [weak self] in
                guard let self else { return false }
                let windowReady = await MainActor.run { windowIsAvailable() }
                guard windowReady else { return false }
                return await self.mcpResidentTargetIsCurrent(target)
            }
        )
    }

    /// Paired Remote can send to the exact writer even when the session has no MCP registration.
    func submitRemoteSessionMessage(
        to session: TabSession, sessionID: UUID, workspaceID: UUID, text: String,
        attachments: [AgentFileAttachment], validateDispatch: @escaping W25ThrowingMainCheck
    ) async throws -> MCPInstructionDispatch {
        try await validateDispatch()
        guard let tabID = sessions.first(where: { $0.value === session })?.key else {
            throw MCPError.invalidParams(Self.mcpResidentTargetError)
        }
        return try await submitRemoteSessionMessage(
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: workspaceID,
            text: text,
            attachments: attachments,
            validateDispatch: validateDispatch
        )
    }

    func submitRemoteSessionMessage(
        tabID: UUID, sessionID: UUID, workspaceID: UUID, text: String,
        attachments: [AgentFileAttachment], validateDispatch: @escaping W25ThrowingMainCheck
    ) async throws -> MCPInstructionDispatch {
        return try await runtimeHost.w25SubmitRemoteSessionMessage(
            tabID: tabID,
            sessionID: sessionID,
            workspaceID: workspaceID,
            text: text,
            attachments: attachments,
            environmentProvider: { [weak self] in await self?.managedInputEnvironment() },
            claimIdleTurn: { [weak self] tabID, sessionID in
                await self?.claimResidentIdleTurn(tabID: tabID, sessionID: sessionID)
            },
            validateDispatch: validateDispatch
        )
    }

    func agentsMapSubmitResidentTask(
        _ target: MCPResidentTarget, incarnation: AgentsMapDirectSend.Target, requestID: UUID, text: String,
        when: AgentsMapDirectSend.SubmitWhen? = nil,
        writer: AgentSessionRuntimeStore.Command,
        externalInputMetadata: AgentExternalInputMetadata = .init(origin: .agentsMap, clientLabel: "Agents Map"),
        windowIsCurrent: @escaping @MainActor () -> Bool
    ) async -> AgentsMapDirectSend.Response {
        await runtimeHost.w25AgentsMapSubmitResidentTask(
            tabID: target.endpoint.tabID,
            endpoint: target.endpoint,
            incarnation: incarnation,
            requestID: requestID,
            text: text,
            when: when,
            writer: writer,
            externalInputMetadata: externalInputMetadata,
            environmentProvider: { [weak self] in await self?.managedInputEnvironment() },
            claimIdleTurn: { [weak self] tabID, sessionID in
                await self?.claimResidentIdleTurn(tabID: tabID, sessionID: sessionID)
            },
            windowIsCurrent: windowIsCurrent
        )
    }
}
