import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptWorkspaceCore

/// Admission for `agent_run` calls on an executable Agent route. A transport receipt proves the
/// caller, not access to a named child; target provenance is checked separately.
@AgentSessionActor
struct AgentRunHostAdmission {
    enum Caller {
        /// Runs started by an Agent chat are its children.
        case agent(Agent)
        /// Chats started by an outside app belong to the user, like chats started by hand.
        case tab(MCPBoundTab, MCPTabClientResources)
    }

    struct Agent {
        let host: AgentSessionRuntimeHost
        let command: AgentSessionRuntimeStore.Command
        let activation: AgentSessionHostWorkspaceActivation
        let rootLease: AgentHostWorkspaceResources.Lease
        let connection: MCPHostRouteResources.FileReadConnection
    }

    let origin: Caller
    let route: MCPHostRouteResources
    let invocation: ToolInvocationContext
    let workspaceID: UUID
    let connectionID: UUID
    let connection: MCPHostRouteResources.FileReadConnection?
    let authority: DomainWorkspaceAuthorityClient

    init(host: AgentSessionRuntimeHost, invocation: ToolInvocationContext) async throws {
        let connection = try host.route.fileReadConnection(metadata: invocation.metadata)
        guard let source = host.hostFileCommand(connection), let activation = host.workspaceActivation,
              let lease = activation.workspaceLease, lease.rootsAreCurrent,
              await ServerNetworkManager.shared.runPurpose(for: connection.connectionID) == .agentModeRun
        else { throw MCPFileToolAuthorityFailure.unavailable }
        origin = .agent(.init(host: host, command: source, activation: activation, rootLease: lease, connection: connection))
        route = host.route
        self.invocation = invocation
        workspaceID = source.identity.workspaceID
        connectionID = connection.connectionID
        self.connection = connection
        authority = activation.authority
        try await requireCurrent()
    }

    init(tab: MCPBoundTab, resources: MCPTabClientResources) async throws {
        try await tab.requireCurrent()
        origin = .tab(tab, resources)
        route = tab.route
        invocation = tab.invocation
        workspaceID = tab.workspaceID
        connectionID = tab.connectionID
        connection = tab.connection
        authority = tab.route.workspaceAuthority
    }

    var agent: Agent? {
        guard case let .agent(agent) = origin else { return nil }
        return agent
    }

    var caller: DomainAgentSessionCallerIdentity {
        agent.map { .agentSession($0.command.identity.sessionID) } ?? .administrativePrincipal
    }

    /// The chat that owns the runs this caller starts.
    var parentSessionID: UUID? {
        agent?.command.identity.sessionID
    }

    var lookupSource: AgentWorkspaceLookupContextSource {
        connection?.lookupSource ?? .init(activeAgentSessionID: nil, worktreeBindingState: .notApplicable)
    }

    /// An outside app may move to another tab, or its tab may close, while it waits for a run. Only
    /// a start still needs the tab; see `requireSpawnSource`.
    var sourceIsCurrent: Bool {
        guard !Task.isCancelled else { return false }
        switch origin {
        case let .agent(agent):
            return agent.rootLease.rootsAreCurrent && agent.host.workspaceActivation === agent.activation
                && agent.activation.owns(scope: agent.host.scope, route: agent.host.route)
                && agent.host.hostFileCommand(agent.connection)?.identity == agent.command.identity
        case let .tab(tab, _):
            return !route.isClosing && tab.namedWindow?.isOpen != false
        }
    }

    func requireCurrent() async throws {
        try Task.checkCancellation()
        guard sourceIsCurrent else { throw MCPFileToolAuthorityFailure.superseded }
        guard agent != nil else { return }
        guard await ServerNetworkManager.shared.validateToolInvocationContext(
            invocation, expectedWindowID: route.identity.routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
        ), sourceIsCurrent else { throw MCPFileToolAuthorityFailure.superseded }
    }

    /// New child publication advances the workspace revision. Recheck the originating carrier
    /// and roots, rather than requiring the entire pre-publication document to remain unchanged.
    func canonicalWorkspace() async throws -> WorkspaceModel {
        let current = try await canonicalSnapshot()
        guard let workspace = try? WorkspaceModel.sessionWorkspace(from: current.document),
              workspace.id == workspaceID, !workspace.isEphemeral
        else { throw MCPFileToolAuthorityFailure.superseded }
        return workspace
    }

    /// The workspace a new chat is added to.
    func writableWorkspace() async throws -> WorkspaceModel {
        let health = try await canonicalSnapshot().health
        try AgentRunMCPToolService.requireWritableWorkspaceAuthority(
            DomainWorkspaceAuthorityIssue(workspaceID: workspaceID, operation: "agent_admission", health: health)
        )
        let workspace = try await canonicalWorkspace()
        guard !workspace.isSystemWorkspace else {
            throw MCPError.invalidParams("Cannot start an agent run from the default system workspace. Open or select a project workspace and try again.")
        }
        return workspace
    }

    /// The chat's one owner, opening the saved chat when none has it open. Hold
    /// `beginPreparedOversightPreparation` for as long as the chat has to stay open.
    func loadedWriter(
        _ sessionID: UUID, allowsParent: @AgentSessionActor (UUID?) -> Bool = { _ in true }
    ) async throws -> AgentSessionRuntimeStore.Writer {
        let environment = try await providerEnvironment()
        let linksHost = await WindowStatesManager.shared.agentSessionLinksHost
        let prepared = await linksHost.prepareSavedOversightTarget(
            sessionID, providerEnvironment: environment, workspaceID: workspaceID,
            allowsParent: allowsParent, isStillAuthorized: { sourceIsCurrent }
        )
        switch prepared {
        case let .success(writer): return writer
        case let .failure(.restorationInterrupted(message)): throw MCPError.invalidParams(message)
        case let .failure(failure): throw failure
        }
    }

    func canonicalSnapshot() async throws -> DomainWorkspaceSnapshot {
        try await requireCurrent()
        guard let current = await authority.canonicalWorkspaceSnapshot(workspaceID),
              provesCanonicalCarrier(in: current) else { throw MCPFileToolAuthorityFailure.superseded }
        return current
    }

    func provesCanonicalCarrier(in snapshot: DomainWorkspaceSnapshot) -> Bool {
        guard sourceIsCurrent, snapshot.document.workspaceID == workspaceID else { return false }
        guard let agent else { return snapshot.health != .removed }
        return snapshot.health.acceptsMutations
            && agent.activation.executionTab(in: snapshot, command: agent.command) != nil
            && snapshot.document.metadata.canonicalLoadableRepoPathSet
            == agent.rootLease.snapshot.document.metadata.canonicalLoadableRepoPathSet
    }

    /// The loaded folders a new chat works in.
    func rootLease() async throws -> AgentHostWorkspaceResources.Lease {
        switch origin {
        case let .agent(agent): agent.rootLease
        case let .tab(tab, resources): try await resources.lease(.init(workspaceID: tab.workspaceID, contextID: tab.tabID ?? UUID()))
        }
    }

    /// The checkout of the caller's own chat, for a new chat to work in too.
    func inheritedWorktreeBindings() throws -> [AgentSessionWorktreeBinding] {
        let source = lookupSource
        if agent == nil, source.worktreeBindingState == .unhydrated || source.worktreeBindingState == .unavailable {
            throw MCPError.invalidParams("agent_run.start cannot inherit the explicit-tab worktree because its frozen launch source is unavailable.")
        }
        return source.worktreeBindings
    }

    func resolveStartSelection(
        arguments: [String: Value], resolvedTabID: UUID?
    ) async throws -> AgentMCPSelectionResolver.ResolvedSelection {
        try await requireCurrent()
        let settings = try await providerEnvironment().settings
        let availability = await W25AppHostMainActorBridge.agentModeAvailabilityContext(settings: settings)
        try await requireCurrent()
        let modelID = AgentMCPToolHelpers.normalizedString(arguments["model_id"])
        let defaultTaskLabel = AgentRunMCPToolService.defaultTaskLabelForStart(resolvedTabID: resolvedTabID)
        let targetWorkspaceID = workspaceID
        return try await MainActor.run {
            try AgentMCPSelectionResolver.resolve(
                modelID: modelID,
                defaultTaskLabel: defaultTaskLabel,
                availability: availability,
                workspaceID: targetWorkspaceID
            )
        }
    }

    /// Capture from the admitted carrier before child publication or routing can suspend.
    /// A review-source failure is recorded with the true parent, never the child or a presenter.
    func captureOracleReviewSource() async -> AgentRunOracleReviewSource {
        do {
            switch origin {
            case let .agent(agent):
                let origin = try await agent.host.captureHostFileInvocation(invocation)
                guard origin.command.identity == agent.command.identity else { throw MCPFileToolAuthorityFailure.superseded }
                let workspace = try WorkspaceModel.sessionWorkspace(from: origin.lease.snapshot.document)
                return try await .captured(origin.freezeOracleReviewSource(workspace: workspace, storageDirectory: route.workspaceStorageDirectory))
            case let .tab(tab, resources):
                return try await .captured(tab.freezeOracleReviewSource(resources))
            }
        } catch {
            return .unavailable(.init(
                delegationID: UUID(), sourceTabID: agent?.command.writer.session.tabID ?? connection?.context.contextID ?? UUID(), workspaceID: workspaceID,
                sourceAgentSessionID: parentSessionID ?? lookupSource.activeAgentSessionID,
                sourceAgentRunID: agent?.connection.runID, reason: .sourceCaptureFailed(error.localizedDescription)
            ))
        }
    }

    func executeAgentRun(_ args: [String: Value]) async throws -> Value {
        switch try await makeHostToolService().resolveOperation(args) {
        case .start:
            if case let .tab(tab, _) = origin, !tab.hasTab {
                throw MCPError.invalidParams(MCPBoundTab.unboundRefusalMessage(tool: .agentRun, name: MCPWindowToolName.agentRun))
            }
            return try await executeCanonicalStart(args)
        case .poll: return try await executeControlRead(args, poll: true)
        case .wait: return try await executeControlRead(args, poll: false)
        case .cancel: return try await executeControlCancellation(args)
        case .steer: return try await executeControlSteer(args)
        case .respond: return try await executeControlResponse(args)
        }
    }

    /// What a chat started or continued by this caller runs with.
    func providerEnvironment() async throws -> AppSavedAgentSessionExecution.ProviderEnvironment {
        switch origin {
        case let .agent(agent):
            guard sourceIsCurrent, let providerSettings = agent.activation.providerSettings,
                  let transport = route.hostProviderTransport
            else { throw MCPFileToolAuthorityFailure.superseded }
            return .init(
                resources: agent.host.providerResources, settings: providerSettings,
                claudeControllerFactory: agent.host.claudeControllerFactory, mcpTransport: transport,
                modelRouterSettings: agent.host.modelRouterSettingsStore
            )
        case let .tab(_, resources):
            var environment = try await resources.providers().agents
            guard sourceIsCurrent, let transport = route.hostProviderTransport else { throw MCPFileToolAuthorityFailure.superseded }
            environment.mcpTransport = transport
            environment.modelRouterSettings = resources.settings
            return environment
        }
    }

    func requireSpawnSource() throws {
        try Task.checkCancellation()
        guard sourceIsCurrent else { throw MCPFileToolAuthorityFailure.superseded }
        if case let .tab(tab, _) = origin {
            guard tab.holdsTab else { throw MCPFileToolAuthorityFailure.superseded }
            return
        }
        guard let session = agent?.command.writer.session else { return }
        if let failure = session.operationAdmissionFailureMessage { throw MCPError.invalidParams(failure) }
        guard session.mcpControlContext == nil || session.parentSessionID == nil else {
            throw MCPError.invalidParams("Sub-agents cannot start additional agent runs. Only top-level MCP-started agent sessions may spawn sub-agents; sub-agents with an engineer, pair, or design task role may start read-only explore children with agent_explore.")
        }
    }

    func target(_ sessionID: UUID, for operation: DomainAgentSessionTargetOperation) throws -> AgentSessionRuntimeStore.Command {
        guard sourceIsCurrent else { throw MCPFileToolAuthorityFailure.superseded }
        guard case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(sessionID: sessionID, expectedWorkspaceID: workspaceID),
              let command = try? writer.admitCommand().get(), writer.session.hasLoadedPersistedState
        else {
            throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
        }
        try requireTarget(command, for: operation)
        return command
    }

    func requireTarget(_ command: AgentSessionRuntimeStore.Command, for operation: DomainAgentSessionTargetOperation) throws {
        let sessionID = command.identity.sessionID
        guard sourceIsCurrent, command.isCurrent, command.identity.workspaceID == workspaceID else {
            throw AgentSessionTargetOperationGuard.denialError(sessionID: sessionID)
        }
        try AgentSessionTargetOperationGuard.require(
            operation: operation, caller: caller,
            provenance: .known(targetSessionID: sessionID, parentSessionID: command.writer.session.parentSessionID),
            reference: sessionID.uuidString
        )
    }
}
