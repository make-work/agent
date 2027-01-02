import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension AgentSessionRuntimeHost {
    /// Install the route's catalog independently of session startup. An activation contributes
    /// its exact root lease; two activations sharing a route can reuse the same catalog, never
    /// each other's lease or run adapter.
    func registerHostCatalog(service: MCPService) async throws {
        // An independent host can start before global registration. Recheck its lease after the wait.
        await MCPCanonicalToolSchemaCache.prepareForUse()
        try Task.checkCancellation()
        guard let activation = workspaceActivation, activation.owns(scope: scope, route: route),
              let workspaceID = activation.key.owner.workspaceID, activation.workspaceLease?.rootsAreCurrent == true
        else { throw AgentHostWorkspaceResources.Failure.authorityUnavailable }
        try await route.registerHostCapabilities(service: service, workspaceID: workspaceID)
        guard activation.owns(scope: scope, route: route), !Task.isCancelled else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
    }
}

extension MCPHostRouteResources {
    /// `tabClients` serves outside apps. Without it, the route accepts only calls from runs.
    @discardableResult
    func registerHostCapabilities(
        service: MCPService, workspaceID: UUID, tabClients: MCPTabClientResources? = nil
    ) async throws -> MCPDomainToolRegistrationHandle {
        try await registerHostCapabilities(service: service, workspaceID: { workspaceID }, tabClients: tabClients)
    }

    /// Registers the independent host catalog with a dynamic workspace resolver for window routes.
    @discardableResult
    func registerHostCapabilities(
        service: MCPService,
        workspaceID: @escaping @Sendable () -> UUID?,
        tabClients: MCPTabClientResources? = nil,
        runRouting: RunRouting? = nil
    ) async throws -> MCPDomainToolRegistrationHandle {
        guard identity.kind == .independent,
              await ensureRegistered(workspaceID: workspaceID(), contextID: nil, revision: 0) != nil
        else {
            throw AgentHostWorkspaceResources.Failure.authorityUnavailable
        }
        let routeToolSupport: MCPRouteToolSupport = tabClients == nil
            ? MCPIndependentHostCapabilities.independentRouteToolSupport
            : .unrestricted
        if usesHostCapabilities, let existing = catalogHandle, await hasActiveCatalog() {
            guard hasHostTransport(service) else { throw RegistrationFailure.differentCatalog }
            return existing
        }
        if let reusable = reusableHostCatalog(for: service, routeToolSupport: routeToolSupport) {
            return try await registerCatalog(reusable)
        }
        let fileTools = MCPIndependentHostCapabilities.fileTools
        let binder = makeToolBinder(
            service: service,
            validateInvocation: { invocation, routeID, owner in
                await ServerNetworkManager.shared.validateToolInvocationContext(
                    invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: owner
                )
            }, independentFileReads: fileTools,
            independentHostTools: tabClients == nil
                ? MCPIndependentHostCapabilities.hostTools
                : MCPIndependentHostCapabilities.hostTools.union(MCPIndependentHostCapabilities.TabClientTool.allCases.map(\.rawValue)),
            admitTabClient: { [weak self] invocation, args in
                guard let self, let tabClients else { return false }
                return try await admitTabClient(invocation, args: args, workspaceID: workspaceID(), resources: tabClients)
            },
            captureIndependentOrigin: { [weak self] invocation in
                guard let origin = self?.canonicalHostInvocation(invocation.metadata) else { return nil }
                let session = origin.command.writer.session
                guard let endpoint = origin.host.scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                      let runID = session.runID, let attemptID = session.activeRunAttemptID else { return nil }
                return .init(endpoint: endpoint, runID: runID, runAttemptID: attemptID)
            }, captureIndependentWaitInput: { endpoint in
                AgentSessionLinkRuntimeBridge.shared.captureWaitInput(for: endpoint)
            }, windowExecution: { _, _, _, _ in throw MCPError.invalidRequest("This Agent route has no presenter") }
        )
        let worktrees = MCPWorktreeToolProvider(canonicalCommand: { [weak self] invocation in
            self?.canonicalHostInvocation(invocation.metadata)?.command
        })
        let definitions = try MCPAppToolGroup.orderedToolNames.map { name in
            guard let definition = MCPDomainCanonicalToolDefinitions.definition(named: name) else {
                throw MCPAppToolCatalogMaterializationError.missingCanonicalTools([name])
            }
            return definition
        }
        let bindings = definitions.map { definition in
            MCPDomainToolBinding(definition: definition) { [weak self] args in
                let name = definition.name
                func refuseSupersededOrigin() async throws -> Value {
                    guard name == MCPWindowToolName.fileActions else { throw MCPFileToolAuthorityFailure.superseded }
                    // Preserve the same pre-effect receipt when the route disappears before host dispatch.
                    return try await MCPFileActionExecution.reply(args: args) { _, _, _, _, _, _ in
                        throw MCPFileToolAuthorityFailure.superseded
                    }
                }
                guard let self else { return try await refuseSupersededOrigin() }
                let invocation = try MCPInvocationContextBridge.require(toolName: name, expectedWindowID: identity.routeID)
                let origin = await toolOrigin(invocation, unboundWorkspaceID: tabClients == nil ? nil : workspaceID())
                if case let .discoveryRun(discovery) = origin {
                    return try await discovery.execute(name: name, args: args, invocation: invocation)
                }
                #if DEBUG
                    if name == MCPWindowToolName.contextBuilder, let handler = test_windowRunContextBuilderHandler {
                        return try await handler(args, invocation)
                    }
                #endif
                if name == MCPWindowToolName.history { return try await historyProvider.execute(args: args) }
                if case let .boundTab(tab) = origin {
                    guard let tabClients else { throw MCPFileToolAuthorityFailure.unavailable }
                    return try await tab.execute(name: name, args: args, resources: tabClients)
                }
                guard case let .agentSession(session) = origin else { return try await refuseSupersededOrigin() }
                let host = session.host
                if fileTools.contains(name) {
                    guard let connection = try? fileReadConnection(metadata: invocation.metadata),
                          await host.hostFileCommand(connection) != nil,
                          let lease = await host.workspaceActivation?.catalogFileLease
                    else { throw MCPFileToolAuthorityFailure.unavailable }
                    guard let binding = await host.makeHostFileReadResources(lease).binding(named: name, route: self) else {
                        throw MCPFileToolAuthorityFailure.unavailable
                    }
                    let reply = try await binding(args)
                    guard await host.hostFileCommand(connection) != nil else {
                        return try MCPFileToolProvider.authorityFailureValue(toolName: name, args: args, failure: .superseded)
                    }
                    return reply
                }
                guard let tool = MCPIndependentHostCapabilities.HostTool(rawValue: name) else {
                    throw MCPError.invalidRequest("Tool \(name) is not available through this independent Agent route")
                }
                switch tool {
                case .manageSelection:
                    return try await host.executeHostSelection(args: args, invocation: invocation)
                case .contextBuilder:
                    return try await ContextBuilderExecutionService.whileSwitchedOn {
                        try await host.executeHostContextBuilder(args, invocation: invocation)
                    }
                case .askOracle, .oracleChatLog:
                    return try await host.executeHostOracle(name: name, args: args, invocation: invocation)
                case .git:
                    return try await host.executeHostGit(args, invocation: invocation)
                case .fileActions:
                    return try await host.executeHostFileActions(args, invocation: invocation)
                case .applyEdits:
                    return try await host.executeHostApplyEdits(args, invocation: invocation)
                case .askUser:
                    return try await host.executeHostAskUser(args, invocation: invocation)
                case .agentSelf:
                    return try await host.executeHostSelf(args, invocation: invocation)
                case .selfConfigureWake:
                    return try await host.executeHostSelfConfigureWake(args, invocation: invocation)
                case .setStatus:
                    return try await host.executeHostSetStatus(args, invocation: invocation)
                case .agentSessionLink:
                    return try await host.executeHostSessionLink(args, invocation: invocation)
                case .becomeOverseer:
                    return try await host.executeHostBecomeOverseer(args, invocation: invocation)
                case .agentManage:
                    return try await host.executeHostAgentManage(args, invocation: invocation)
                case .agentRun:
                    return try await AgentRunHostAdmission(host: host, invocation: invocation).executeAgentRun(args)
                case .manageWorktree:
                    return try await Value(worktrees.executeManageWorktree(args: args, invocationContext: invocation))
                case .sessionAdmin:
                    return try await host.executeHostSessionAdmin(args, invocation: invocation)
                }
            }
        }
        let interactions = DomainLongRunningInteractionAdapter(
            isAvailable: { [weak self] request in
                guard let invocation = try? MCPInvocationContextBridge.require(toolName: MCPWindowToolName.askUser),
                      let connectionID = invocation.connectionID, request.clientID == connectionID else { return false }
                return await self?.hostQuestionTimeout(invocation.metadata) != nil
            }, resolveDefaultTimeoutSeconds: { [weak self] request in
                let invocation = try MCPInvocationContextBridge.require(toolName: MCPWindowToolName.askUser)
                guard let connectionID = invocation.connectionID, request.clientID == connectionID,
                      let timeout = await self?.hostQuestionTimeout(invocation.metadata)
                else {
                    throw MCPError.invalidParams("The originating Agent question owner is unavailable")
                }
                return timeout
            }, cancel: { requestID in
                await MCPAskUserPresentationCoordinator.shared.cancel(requestID: requestID)
            }
        )
        do {
            return try await registerCatalog(MCPAppToolCatalogRegistration(
                windowID: identity.routeID, routeToolSupport: routeToolSupport, providers: [], sharedBindings: bindings, runtime: binder,
                runRouting: runRouting, hostInteractionAdapter: interactions, hostTransport: service, hostModelEndpoint: { [weak self] metadata in
                    self?.canonicalHostCatalogObserver(metadata)
                }
            ))
        } catch RegistrationFailure.differentCatalog {
            if usesHostCapabilities, let existing = catalogHandle, await hasActiveCatalog(), hasHostTransport(service) {
                return existing
            }
            if let reusable = reusableHostCatalog(for: service, routeToolSupport: routeToolSupport) {
                return try await registerCatalog(reusable)
            }
            throw RegistrationFailure.differentCatalog
        }
    }

    /// Nil when the caller may not ask questions.
    private func hostQuestionTimeout(_ metadata: MCPRequestMetadata) async -> TimeInterval? {
        if let discovery = discoveryRun(metadata) as? HostContextBuilderRun {
            return await W25AppHostMainActorBridge.discoveryQuestionTimeout(discovery)
        }
        guard let origin = canonicalHostInvocation(metadata),
              await origin.host.hostInteractionCommand(metadata) != nil else { return nil }
        return await origin.host.hostQuestionTimeout()
    }

    /// Shows the question in the chat of `command`, and waits for the answer.
    func askUser(
        _ args: [String: Value], invocation: ToolInvocationContext, defaultTimeout: TimeInterval, comesFromItsRun: Bool = true,
        in command: @escaping @AgentSessionActor () async -> AgentSessionRuntimeStore.Command?
    ) async throws -> Value {
        guard let asked = await command(), let interactions = asked.writer.scope.installedInteractions else {
            throw MCPError.invalidParams("The originating Agent question owner is unavailable")
        }
        let parsed = try MCPAskUserToolProvider.parseAskUserInteraction(
            args: args, defaultTimeout: DomainInteractionPresentationContext.deadline?.originalTimeoutSeconds ?? defaultTimeout
        )
        let result = try await MCPAskUserToolProvider.withAgentQuestionPresentation(
            requestID: DomainInteractionPresentationContext.requestID
        ) { [weak self] in
            guard let self, await command()?.identity == asked.identity,
                  await ServerNetworkManager.shared.validateToolInvocationContext(
                      invocation, expectedWindowID: identity.routeID, expectedServerViewModelIdentity: ObjectIdentifier(self)
                  ) else { throw MCPFileToolAuthorityFailure.superseded }
            return try await interactions.askUser(command: asked, interaction: parsed.interaction, comesFromItsRun: comesFromItsRun)
        }
        return await W25AppHostMainActorBridge.askUserResponseValue(
            result, includeLegacyResponse: parsed.includeLegacyResponse
        )
    }
}

extension AgentSessionRuntimeHost {
    /// Preserve managed-lane forwarding without carrying child-only arguments or picking a window.
    func forwardHostAgentRunSteer(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try Task.checkCancellation()
        let allowedKeys: Set = ["op", "session_id", "message", "idempotency_key", "wait"]
        if let rejected = args.keys.sorted().first(where: {
            !allowedKeys.contains($0) || ($0 == "wait" && args[$0] != .bool(false))
        }) {
            throw MCPError.invalidParams(
                "Managed lane steering uses agent_session_link steer. Rejected argument '\(rejected)': only op, session_id, message, idempotency_key, and literal wait=false are supported. Nothing was delivered."
            )
        }
        let disabledTools = await ToolAvailability.disabledTools()
        guard !disabledTools.contains(MCPWindowToolName.agentSessionLink) else {
            throw MCPError.invalidParams("Oversight steering is disabled. Enable agent_session_link in tool settings, then use its steer operation under a Manage link.")
        }
        var forwarded: [String: Value] = [
            "op": .string("steer"),
            "idempotency_key": args["idempotency_key"] ?? .string(UUID().uuidString)
        ]
        forwarded["session_id"] = args["session_id"]
        forwarded["message"] = args["message"]
        return try await executeHostSessionLink(forwarded, invocation: invocation)
    }

    func executeHostAgentManage(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let raw = AgentMCPToolHelpers.normalizedString(args["op"]),
              let operation = MCPIndependentHostCapabilities.HostAgentManageOperation(rawValue: raw.lowercased())
        else {
            throw MCPError.invalidRequest("This independent Agent route requires agent_manage op list_agents or list_workflows")
        }
        guard let command = await hostInteractionCommand(invocation.metadata) else { throw MCPFileToolAuthorityFailure.superseded }
        switch operation {
        case .listWorkflows:
            guard args["roles_only"] == nil else { throw MCPError.invalidParams("roles_only applies to list_agents.") }
            let disabledTools = await ToolAvailability.disabledTools()
            return AgentManageMCPToolService.listWorkflows(
                AgentWorkflowStore.sharedAllWorkflowsSnapshot(), routeToolSupport: effectiveWorkflowRouteToolSupport,
                sessionPolicy: command.writer.session.workflowSessionPolicy,
                disabledToolNames: disabledTools
            )
        case .listAgents:
            return try await listHostAgents(args, invocation: invocation, command: command)
        }
    }

    private func listHostAgents(
        _ args: [String: Value],
        invocation: ToolInvocationContext,
        command: AgentSessionRuntimeStore.Command
    ) async throws -> Value {
        let rolesOnly: Bool
        if let value = args["roles_only"] {
            guard let parsed = AgentMCPToolHelpers.parseBool(value) else { throw MCPError.invalidParams("roles_only must be a boolean value.") }
            rolesOnly = parsed
        } else { rolesOnly = false }
        guard let activation = workspaceActivation,
              let availability = activation.modelAvailability else { throw MCPFileToolAuthorityFailure.superseded }
        let captured = try await captureStartupResources(for: command)
        let workspaceID = command.identity.workspaceID
        let root = try captured.workspace.resolve(bindings: command.writer.session.worktreeBindings)
        let restrictedDiscovery = await W25AppHostMainActorBridge.restrictMCPAgentDiscoveryToRoleLabels(
            store: modelRouterSettingsStore, workspaceID: workspaceID
        )
        let session = command.writer.session
        let choosing = rolesOnly && route.discoveryRun(invocation.metadata) == nil && session.parentSessionID == nil
            && session.mcpControlContext?.taskLabelKind != .explore && session.operationAdmissionFailureMessage == nil
            && effectiveWorkflowRouteToolSupport.supports(toolName: MCPWindowToolName.agentRun, operation: "start")
        let reply = try await AgentManageMCPToolService.listAgents(
            availability: availability, workspaceID: workspaceID, openCodeWorkspacePath: root,
            rolesOnly: rolesOnly, restrictedDiscovery: restrictedDiscovery, chooserSettings: choosing ? modelRouterSettingsStore : nil
        )
        guard await captured.validate(), await hostInteractionCommand(invocation.metadata)?.identity == command.identity else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        return reply
    }

    func hostQuestionTimeout() async -> TimeInterval {
        await W25AppHostMainActorBridge.contextBuilderQuestionTimeoutSeconds(store: modelRouterSettingsStore)
    }
}

extension AgentSessionRuntimeHost {
    func hostInteractionCommand(_ metadata: MCPRequestMetadata) async -> AgentSessionRuntimeStore.Command? {
        if let discovery = route.discoveryRun(metadata) as? AppHostContextBuilderRun,
           discovery.hostObjectID == ObjectIdentifier(self),
           let origin = hostDiscoveryOrigin(for: discovery.runID),
           await W25AppHostMainActorBridge.validateDiscoveryToolSupport(discovery, toolName: MCPWindowToolName.askUser),
           await (try? origin.requireCurrent()) != nil
        {
            return origin.command
        }
        guard let connectionID = metadata.connectionID,
              let connection = try? route.fileReadConnection(metadata: metadata),
              let original = hostFileCommand(connection),
              await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun,
              hostFileCommand(connection)?.identity == original.identity else { return nil }
        return original
    }

    func executeHostSelfConfigureWake(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await AgentSelfMCPToolService.configureWake(
            args: args,
            captureCallOrigin: { AgentSelfMCPCallOrigin.current },
            captureRequestMetadata: { invocation.metadata },
            resolveWakeRoute: { [weak self] metadata, origin in
                guard let self, !route.isClosing, let links = scope.linkExecution,
                      let connectionID = metadata.connectionID,
                      let token = await ServerNetworkManager.shared.authoritativeRunCatalogRouteToken(
                          runID: origin.runID, windowID: origin.endpoint.windowID, tabID: origin.endpoint.tabID
                      ), token.connectionID == connectionID, token.observerEndpoint == origin.endpoint,
                      routeID == origin.endpoint.windowID,
                      workspaceActivation?.isCurrent == true
                else { return nil }
                return .init { [weak self] patch, settings, outbound in
                    await links.agentSelfConfigureWake(
                        patch: patch, origin: origin, settings: settings, outbound: outbound
                    ) { [weak self] in
                        guard let self else { return false }
                        return !route.isClosing && workspaceActivation?.isCurrent == true
                            && route.runRouteBindings.hasCurrentCatalogRouteToken(token, expectedTabID: origin.endpoint.tabID)
                    }
                }
            },
            authority: AgentSessionLinkRuntimeBridge.sharedLinkAuthority
        )
    }

    func executeHostSetStatus(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        guard let connectionID = invocation.metadata.connectionID,
              await ServerNetworkManager.shared.runPurpose(for: connectionID) == .agentModeRun,
              let connection = try? route.fileReadConnection(metadata: invocation.metadata),
              let command = hostFileCommand(connection),
              let activation = workspaceActivation
        else {
            throw MCPFileToolAuthorityFailure.superseded
        }
        let session = command.writer.session
        if session.subscriptionAccountBinding.blocksProviderOperations {
            throw MCPError.invalidParams(AgentSessionSubscriptionBinding.notRunnableMessage)
        }
        let rawName = args["session_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedName: String? = if let rawName, !rawName.isEmpty {
            AgentSession.validatedName(rawName)
        } else {
            nil
        }
        let tabID = session.tabID
        let validatesOrigin: @AgentSessionActor @Sendable () async -> Bool = { [weak self] in
            guard let self,
                  await ServerNetworkManager.shared.validateToolInvocationContext(
                      invocation, expectedWindowID: routeID, expectedServerViewModelIdentity: ObjectIdentifier(route)
                  )
            else { return false }
            return !Task.isCancelled && hostFileCommand(connection)?.identity == command.identity
                && command.isCurrent && workspaceActivation === activation
                && activation.owns(scope: scope, route: route)
        }
        guard await validatesOrigin() else {
            throw MCPFileToolAuthorityFailure.superseded
        }

        var appliedName: String?
        if let requestedName {
            let outcome = try await activation.commitHostTabNameIfDefault(
                requestedName,
                command: command,
                connectionID: connectionID,
                validatesOrigin: validatesOrigin
            )
            switch outcome {
            case .unchanged:
                break
            case let .applied(snapshot, name):
                appliedName = name
                if let snapshot {
                    await W25AppHostMainActorBridge.publishCanonicalOversightMetadata([snapshot])
                } else if let endpoint = scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: tabID) {
                    AgentSessionLinkRuntimeBridge.shared.noteCanonicalOversightTitlesChanged([endpoint])
                }
                // A committed rename survives a rebind. Do not enqueue side effects on a successor.
                guard command.isCurrent, workspaceActivation === activation,
                      activation.owns(scope: scope, route: route),
                      hostFileCommand(connection)?.identity == command.identity
                else { throw MCPFileToolAuthorityFailure.superseded }
                session.isDirty = true
                scope.persistence.scheduleSave(for: tabID)
                scope.mcp.handleObservedMCPStateChange(for: session)
                codexCoordinator.scheduleCodexThreadNameSyncIfPossible(
                    for: session,
                    name: name,
                    explicitThreadID: session.codexConversationID,
                    source: "executeHostSetStatus"
                )
            }
        }

        var result: [String: Value] = [
            "ok": .bool(true),
            "context_id": .string(tabID.uuidString),
            "session_name_applied": .bool(appliedName != nil)
        ]
        if let appliedName {
            result["session_name"] = .string(appliedName)
        }
        return .object(result)
    }

    func executeHostSelf(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let isAgentSelfEnabled = await !ToolAvailability.disabledTools().contains(MCPWindowToolName.agentSelf)
        return try await AgentSelfMCPToolService.execute(
            args: args, isEnabled: { isAgentSelfEnabled }
        ) {
            guard let origin = AgentSelfMCPCallOrigin.current,
                  let endpoint = await hostObserverEndpoint(invocation.metadata), endpoint == origin.endpoint,
                  endpoint.hasResolvedPersistentBinding, let links = scope.linkExecution
            else { throw AgentSelfMCPToolService.unavailableError }
            return .init(
                read: { links.agentSelfContextSnapshot(endpoint: endpoint, origin: origin) },
                compact: { await links.agentSelfCompactMCPAdmission(endpoint: endpoint, origin: origin, note: $0, idempotencyKey: $1) }
            )
        }
    }

    func executeHostAskUser(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let timeout = await hostQuestionTimeout()
        return try await route.askUser(args, invocation: invocation, defaultTimeout: timeout) { [weak self] in
            await self?.hostInteractionCommand(invocation.metadata)
        }
    }

    func executeHostSessionAdmin(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let bridge = AgentSessionLinkRuntimeBridge.shared
        return try await SessionAdminMCPToolService(
            captureRequestMetadata: { invocation.metadata },
            requireTargetWindow: { throw SessionAdminMCPToolService.unavailableError },
            resolveObserverEndpoint: { _, _ in nil }, scopes: { bridge.delegationScopes },
            administration: { bridge.sessionAdministrationFrontDoor },
            openWorkspace: { [self] selector, endpoint, _, metadata in
                try await executeHostWorkspaceOpen(
                    invocation: invocation, selector: selector, endpoint: endpoint, metadata: metadata
                )
            },
            resolveCanonicalObserverEndpoint: { [weak self] in await self?.hostObserverEndpoint($0) }
        ).execute(args: args)
    }

    private func executeHostWorkspaceOpen(
        invocation: ToolInvocationContext,
        selector: SessionAdminMCPToolService.WorkspaceSelector,
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        metadata: MCPRequestMetadata
    ) async throws -> Value {
        guard let ownsOrigin = route.captureWorkspaceOpenOrigin(invocation),
              let originConnection = try? route.fileReadConnection(metadata: invocation.metadata),
              let origin = route.canonicalHostInvocation(invocation.metadata), origin.host === self,
              let activation = workspaceActivation,
              let attempt = origin.command.writer.session.activeRunAttemptID
        else { return await W25AppHostMainActorBridge.overseerWorkspaceOpenIneligible() }
        let session = origin.command.writer.session
        let stopGeneration = session.stopState.cancellationGeneration
        guard !scope.isRetiring, route.hasCurrentModelCatalogRoute, ownsOrigin(endpoint),
              scope.sessions[endpoint.tabID] === session, scope.executableHost === self,
              session.activeRunAttemptID == attempt, session.runState.isActive,
              session.stopState.cancellationGeneration == stopGeneration,
              !session.stopState.isStopping(binding: session.persistentSessionBindingIdentity)
        else { return await W25AppHostMainActorBridge.overseerWorkspaceOpenIneligible() }
        let attachment = scope.presentation.admissionAttachment(for: session)
        return try await W25AppHostMainActorBridge.executeWorkspaceOpen(
            route: route,
            scope: scope,
            scopeID: scope.id,
            sessionObjectID: ObjectIdentifier(session),
            attachment: attachment,
            authority: activation.authority,
            originConnection: originConnection,
            selector: selector,
            endpoint: endpoint,
            metadata: metadata
        )
    }

    private func hostObserverEndpoint(_ metadata: MCPRequestMetadata) async -> DomainAgentSessionLinkEndpointIdentity? {
        guard let command = await hostInteractionCommand(metadata) else { return nil }
        return scope.linkExecution?.agentSessionLinkObserverEndpoint(tabID: command.writer.session.tabID)
    }

    func executeHostBecomeOverseer(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        try await BecomeOverseerMCPToolService(
            captureRequestMetadata: { invocation.metadata },
            resolveObserverEndpoint: { [weak self] in await self?.hostObserverEndpoint($0) }
        ).execute(args: args)
    }

    func executeHostSessionLink(_ args: [String: Value], invocation: ToolInvocationContext) async throws -> Value {
        let resolve: (MCPRequestMetadata) async -> DomainAgentSessionLinkEndpointIdentity? = { [weak self] in await self?.hostObserverEndpoint($0) }
        return try await AgentSessionLinkMCPToolService(
            toolName: MCPWindowToolName.agentSessionLink, captureRequestMetadata: { invocation.metadata },
            requireTargetWindow: { throw MCPError.invalidRequest("This Agent route has no presenter") },
            resolveObserverEndpoint: { _, _ in nil }, withHeartbeat: { connectionID, tool, stage, message, operation in
                let progress = {
                    try await MCPToolHeartbeat.runProgress(
                        connectionID: connectionID, tool: tool, stage: stage, message: message,
                        invocation: invocation, operation: operation
                    )
                }
                guard stage == "wait" else { return try await progress() }
                return try await self.showingWait(message, for: self.hostInteractionCommand(invocation.metadata), progress)
            }, resolveCanonicalObserverEndpoint: resolve, resolveModelObserverEndpoint: resolve,
            captureMessageOrigin: { [route] in route.captureOverseerMessageOrigin(invocation) }
        ).execute(args: args)
    }
}
