import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptShared

/// Who made a tool call on a workspace route. It decides which tools the call may use and which
/// saved context it works on.
enum MCPToolOrigin {
    /// Set by the independent binder for one unbound outside-app call admitted without a tab.
    static let admittedUnboundCallID = BoxedTaskLocal<UUID?>(nil)

    /// A chat's own run, proven by the writer receipt its connection was bound with.
    case agentSession(MCPHostRouteResources.HostInvocation)
    case discoveryRun(any MCPDiscoveryRegistration)
    /// An outside app bound to a tab, or calling a workspace-level tool without one.
    case boundTab(MCPBoundTab)

    static func tabContextRoutingErrorMessage(
        toolName: String,
        runPurpose: MCPRunPurpose? = nil
    ) -> String {
        switch runPurpose {
        case .agentModeRun:
            return "RepoPrompt could not route \(toolName) to the active Agent Mode run. " +
                "Retry the tool call once. If it fails again, tell the user the RepoPrompt connection failed and ask them to restart this Agent Mode run."
        case .discoverRun:
            // Discovery connections cannot call bind_context; never suggest it.
            return "No tab context is bound for \(toolName) in this Context Builder discovery run. " +
                "Retry the tool call once. If it fails again, stop and report that the RepoPrompt connection lost its Context Builder routing."
        case .unknown, nil:
            break
        }
        return "No tab context is bound for \(toolName). To resolve:\n" +
            "• Call 'bind_context' with op='list' to see available windows and context_id values\n" +
            "• Call 'bind_context' with op='bind' and a context_id to bind this connection to a tab context\n" +
            "• Or pass a matching explicit tab context hint for this tool call"
    }

    static func tabContextConflictMessage(
        toolName: String, hint: MCPTabContextHint, bound: MCPTabContextSnapshot
    ) -> String {
        var conflicts: [String] = []
        if hint.tabID != bound.tabID {
            conflicts.append("context_id hint=\(hint.tabID), bound=\(bound.tabID)")
        }
        if let workspaceID = hint.workspaceID, workspaceID != bound.workspaceID {
            conflicts.append("workspace_id hint=\(workspaceID), bound=\(bound.workspaceID?.uuidString ?? "none")")
        }
        if let windowID = hint.windowID, windowID != bound.windowID {
            conflicts.append("window_id hint=\(windowID), bound=\(bound.windowID)")
        }
        return "Explicit tab context hint for \(toolName) conflicts with this connection's authoritative " +
            "tab-context binding: \(conflicts.joined(separator: "; ")); clear or intentionally rebind " +
            "the connection before targeting a different tab context."
    }
}

/// The tab an outside app was bound to when its call arrived, or its workspace alone when a
/// tabless tool was called by an unbound app. A later rebind never moves the call.
struct MCPBoundTab {
    let route: MCPHostRouteResources
    let invocation: ToolInvocationContext
    let workspaceID: UUID
    let connectionID: UUID
    /// Present when the call works in a tab; nil for workspace-level calls from an unbound app.
    let connection: MCPHostRouteResources.FileReadConnection?
    let handle: DomainReadContextHandle?
    /// Set for the helper of a Context Builder run, which works on that run's copy of the tab.
    var staging: TabContextBuilderRun?

    init(
        route: MCPHostRouteResources, invocation: ToolInvocationContext,
        connection: MCPHostRouteResources.FileReadConnection, handle: DomainReadContextHandle,
        staging: TabContextBuilderRun? = nil
    ) {
        self.route = route
        self.invocation = invocation
        workspaceID = connection.context.workspaceID
        connectionID = connection.connectionID
        self.connection = connection
        self.handle = handle
        self.staging = staging
    }

    init(route: MCPHostRouteResources, invocation: ToolInvocationContext, workspaceID: UUID, connectionID: UUID) {
        self.route = route
        self.invocation = invocation
        self.workspaceID = workspaceID
        self.connectionID = connectionID
        connection = nil
        handle = nil
        staging = nil
    }

    var hasTab: Bool {
        connection != nil
    }

    var tabID: UUID? {
        connection?.context.contextID
    }

    var context: DomainContextIdentity? {
        connection?.context
    }

    var lookupSource: AgentWorkspaceLookupContextSource {
        connection?.lookupSource ?? .init(activeAgentSessionID: nil, worktreeBindingState: .notApplicable)
    }

    /// The window the client asked for by ID. Closing that window ends the call; closing any
    /// other window doesn't.
    var namedWindow: MCPExplicitWindowRoutingHint? {
        invocation.metadata.explicitWindowRoutingHint
    }

    /// Check this right before a change, with no wait in between.
    var holdsTab: Bool {
        guard !Task.isCancelled, !route.isClosing, namedWindow?.isOpen != false else { return false }
        return connection.map { route.fileReadConnectionIsCurrent($0) } ?? true
    }

    func isCurrent() async -> Bool {
        guard await ServerNetworkManager.shared.validateToolInvocationContext(
            invocation, expectedWindowID: route.identity.routeID,
            expectedServerViewModelIdentity: ObjectIdentifier(route)
        ) else { return false }
        guard let connection, let handle else { return holdsTab }
        guard let current = try? await route.fileReadHandle(for: connection) else { return false }
        return current.runtimeID == handle.runtimeID && current.connectionGeneration == handle.connectionGeneration
            && current.bindingKind == handle.bindingKind && holdsTab
    }

    func requireCurrent() async throws {
        try Task.checkCancellation()
        guard await isCurrent() else { throw MCPFileToolAuthorityFailure.superseded }
    }
}

extension MCPExplicitWindowRoutingHint {
    var isOpen: Bool {
        MCPRoutingInventory.shared.snapshot.windows.contains { $0.windowIdentity == windowStateIdentity && !$0.isClosing }
    }
}

extension MCPHostRouteResources {
    /// Returns nil when the call's owner is gone. A run's connection never counts as an outside
    /// app, so a call from an ended run is refused instead of running with a client's rights.
    nonisolated func toolOrigin(_ invocation: ToolInvocationContext, unboundWorkspaceID: UUID? = nil) async -> MCPToolOrigin? {
        if MCPToolOrigin.admittedUnboundCallID.get() == invocation.invocationID {
            guard let workspaceID = unboundWorkspaceID, !isClosing,
                  let connectionID = invocation.metadata.connectionID,
                  invocation.metadata.windowID == identity.routeID,
                  invocation.metadata.tabContextHint == nil,
                  runRouteBindings.connectionIDToRunID[connectionID] == nil,
                  await ServerNetworkManager.shared.runPurpose(for: connectionID) == .unknown
            else { return nil }
            return .boundTab(.init(route: self, invocation: invocation, workspaceID: workspaceID, connectionID: connectionID))
        }
        guard let connection = tabClientConnection(invocation.metadata) else { return await runOrigin(invocation) }
        guard await ServerNetworkManager.shared.runPurpose(for: connection.connectionID) == .unknown,
              let handle = try? await fileReadHandle(for: connection) else { return nil }
        return .boundTab(.init(route: self, invocation: invocation, connection: connection, handle: handle))
    }

    private func runOrigin(_ invocation: ToolInvocationContext) -> MCPToolOrigin? {
        if let discovery = discoveryRun(invocation.metadata) { return .discoveryRun(discovery) }
        return canonicalHostInvocation(invocation.metadata).map { .agentSession($0) }
    }

    /// The connection of a call that no run made. `toolOrigin` still has to confirm its purpose.
    nonisolated func tabClientConnection(_ metadata: MCPRequestMetadata) -> FileReadConnection? {
        guard let connection = try? fileReadConnection(metadata: metadata),
              connection.runID == nil, connection.savedCarrierSessionID == nil, connection.writerAtBinding == nil
        else { return nil }
        return connection
    }

    /// Binds an outside app to a tab. Calls it made earlier keep the tab they started with, so
    /// they end.
    func bindTabClient(
        _ connectionID: UUID, clientName: String?, to tab: MCPTabContextSnapshot, onlyIf holds: () -> Bool = { true }
    ) async {
        guard !isClosing else { return }
        var isBound = false
        runRouteBindings.withStableMappings {
            guard holds() else { return }
            runRouteBindings.tabContextByConnectionID[connectionID] = tab
            isBound = true
        }
        guard isBound else { return }
        if let clientName {
            runRouteBindings.lastContextByClientAndWindow[clientName, default: [:]][identity.routeID] = tab
        }
        publishBinding(connectionID: connectionID, context: tab)
        await settleRoutingPublications()
    }

    /// Puts an outside app back in the tab it had before a call that failed moved it to `moved`.
    /// An app that has been bound again since stays where it is.
    nonisolated func undoMove(of connection: FileReadConnection, clientName: String?, to moved: MCPTabContextSnapshot) {
        let id = connection.connectionID
        var isUndone = false
        runRouteBindings.withStableMappings {
            guard runRouteBindings.tabContextByConnectionID[id]?.bindingGeneration == moved.bindingGeneration else { return }
            runRouteBindings.tabContextByConnectionID[id] = connection.tab
            isUndone = true
        }
        guard isUndone else { return }
        // Not awaited, because the main actor may be what the call waited for too long.
        Task { @MainActor in
            if let clientName, runRouteBindings.lastContextByClientAndWindow[clientName]?[identity.routeID]?.bindingGeneration == moved.bindingGeneration {
                runRouteBindings.lastContextByClientAndWindow[clientName]?[identity.routeID] = connection.tab
            }
            guard let current = runRouteBindings.tabContextByConnectionID[id], current.runID == nil,
                  current.tabID == connection.tab.tabID else { return }
            publishBinding(connectionID: id, context: current)
        }
    }

    /// Gives one call a tab and leaves its app unbound, so calls for different tabs can run side by
    /// side. End it with `releaseTab(of:)`.
    nonisolated func bindCall(
        _ callID: UUID, workspaceID: UUID, tab: ComposeTabState, checkout: AgentSessionWorktreeBindingState
    ) {
        runRouteBindings.tabContextByConnectionID[callID] = tabSnapshot(
            tab, workspaceID: workspaceID, checkout: checkout, explicitlyBound: false
        )
    }

    nonisolated func releaseTab(of invocation: ToolInvocationContext) {
        guard let id = bindingID(for: invocation.metadata), id != invocation.connectionID else { return }
        runRouteBindings.tabContextByConnectionID.removeValue(forKey: id)
    }

    nonisolated func tabSnapshot(
        _ tab: ComposeTabState, workspaceID: UUID, checkout: AgentSessionWorktreeBindingState, explicitlyBound: Bool = true
    ) -> MCPTabContextSnapshot {
        var snapshot = MCPTabContextSnapshot(
            tabID: tab.id, windowID: identity.routeID, workspaceID: workspaceID, promptText: tab.promptText,
            selection: tab.selection, selectedMetaPromptIDs: tab.selectedMetaPromptIDs, tabName: tab.name, runID: nil,
            activeAgentSessionID: tab.activeAgentSessionID, worktreeBindingState: checkout, explicitlyBound: explicitlyBound
        )
        snapshot.bindingGeneration = runRouteBindings.takeBindingGeneration()
        snapshot.routeOwnerIdentity = ObjectIdentifier(self)
        return snapshot
    }
}
