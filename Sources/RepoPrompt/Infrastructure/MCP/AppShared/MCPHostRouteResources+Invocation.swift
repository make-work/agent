import Foundation
import MCP
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

extension MCPHostRouteResources {
    typealias IndependentOriginCapture = @AgentSessionActor (ToolInvocationContext) -> AgentSelfMCPCallOrigin?
    typealias IndependentWaitInputCapture = @AgentSessionActor (DomainAgentSessionLinkEndpointIdentity) -> DomainAgentSessionLinkWaitInput

    /// The existing catalog consumes this binder for both route kinds. Only explicitly migrated
    /// capabilities may execute independently; unmigrated tools remain physical-window only.
    nonisolated func makeToolBinder(
        service: MCPService,
        validateInvocation: @escaping MCPToolInvocationValidator,
        independentFileReads: Set<String> = [],
        independentHostTools: Set<String> = [],
        admitTabClient: @escaping @Sendable (ToolInvocationContext, [String: Value]) async throws -> Bool = { _, _ in false },
        captureIndependentOrigin: IndependentOriginCapture? = nil,
        captureIndependentWaitInput: IndependentWaitInputCapture? = nil,
        allowsWindowFallback: Bool = false,
        windowExecution: @escaping MCPAppToolBinder.ExecuteTool
    ) -> MCPAppToolBinder {
        MCPAppToolBinder(windowID: identity.routeID) { [self] name, freshness, arguments, implementation in
            try await invokeBoundTool(
                service: service, name: name, freshness: freshness, arguments: arguments,
                validateInvocation: validateInvocation, independentFileReads: independentFileReads,
                independentHostTools: independentHostTools, admitTabClient: admitTabClient, captureIndependentOrigin: captureIndependentOrigin,
                captureIndependentWaitInput: captureIndependentWaitInput,
                allowsWindowFallback: allowsWindowFallback,
                windowExecution: windowExecution, implementation: implementation
            )
        }
    }

    private nonisolated func invokeBoundTool(
        service: MCPService, name: String, freshness: MCPToolFreshnessPolicy,
        arguments: [String: Value], validateInvocation: @escaping MCPToolInvocationValidator,
        independentFileReads: Set<String>, independentHostTools: Set<String>,
        admitTabClient: @Sendable (ToolInvocationContext, [String: Value]) async throws -> Bool,
        captureIndependentOrigin: IndependentOriginCapture?,
        captureIndependentWaitInput: IndependentWaitInputCapture?,
        allowsWindowFallback: Bool,
        windowExecution: @escaping MCPAppToolBinder.ExecuteTool,
        implementation: @escaping MCPAppToolBinder.ProviderImplementation
    ) async throws -> Value {
        // Capture exactly once, before preparation or provider work can suspend.
        let context = try service.captureInvocationContext(toolName: name, expectedWindowID: identity.routeID)
        let requiresBoundFileContext = independentFileReads.contains(name)
        let isServed = name == MCPWindowToolName.history || requiresBoundFileContext || independentHostTools.contains(name)
        if !allowsWindowFallback || isServed {
            defer { releaseTab(of: context) }
            let isUnboundTabClient = isServed ? try await admitTabClient(context, arguments) : false
            // An outside app has no run whose facts would need the main actor.
            let isTabClient = isServed && (isUnboundTabClient || tabClientConnection(context.metadata) != nil)
            let origin = if isTabClient {
                invocationOrigin(context, requiresBoundFileContext: requiresBoundFileContext)
            } else {
                try await runInvocationOrigin(
                    context, isServed: isServed, requiresBoundFileContext: requiresBoundFileContext,
                    captureOrigin: captureIndependentOrigin, captureWaitInput: captureIndependentWaitInput
                )
            }
            // Only explicitly migrated read capabilities may use route-owned preparation.
            // A future freshness requirement must not be silently bypassed here.
            guard case .providerManaged = freshness else {
                throw MCPError.internalError("Independent reads require their provider-managed freshness contract")
            }
            return try await executeIndependentReadInvocation(
                context, requiresBoundFileContext: requiresBoundFileContext, origin: origin, validateInvocation: validateInvocation
            ) {
                try await MCPToolOrigin.admittedUnboundCallID.withValue(isUnboundTabClient ? context.invocationID : nil) {
                    try await AgentSelfMCPCallOrigin.currentTaskLocal.withValue(origin.call) {
                        try await implementation(.init(toolName: name, windowID: self.identity.routeID, context: context), arguments)
                    }
                }
            }
        }
        return try await MCPInvocationContextBridge.withInvocation(context) {
            try await windowExecution(name, freshness, arguments, implementation)
        }
    }

    /// Who made a call and what its connection was bound to, taken together before anything suspends.
    private struct InvocationOrigin {
        /// The run whose binding the connection had. Independent routes never borrow the selected
        /// window or a manager fallback to manufacture it.
        let runID: UUID?
        let fileContext: MCPTabContextSnapshot?
        var call: AgentSelfMCPCallOrigin?
        var waitInput: DomainAgentSessionLinkWaitInput?
    }

    private nonisolated func invocationOrigin(_ context: ToolInvocationContext, requiresBoundFileContext: Bool) -> InvocationOrigin {
        guard let connectionID = context.connectionID, let bindingID = bindingID(for: context.metadata) else {
            return .init(runID: nil, fileContext: nil)
        }
        let bound = runRouteBindings.tabContextByConnectionID[bindingID]
        return .init(
            runID: runRouteBindings.connectionIDToRunID[connectionID] ?? bound?.runID,
            fileContext: requiresBoundFileContext ? bound : nil
        )
    }

    private func runInvocationOrigin(
        _ context: ToolInvocationContext, isServed: Bool, requiresBoundFileContext: Bool,
        captureOrigin: IndependentOriginCapture?,
        captureWaitInput: IndependentWaitInputCapture?
    ) async throws -> InvocationOrigin {
        let name = context.toolName
        let discovery = discoveryRun(context.metadata)
        if let discovery, await !discovery.toolSupport.supports(toolName: name) {
            throw MCPError.invalidRequest("Tool \(name) is unavailable during discovery")
        }
        guard discovery != nil || isServed else {
            throw MCPError.invalidRequest("Tool \(name) is not supported by the independent Agent session route")
        }
        var origin = invocationOrigin(context, requiresBoundFileContext: requiresBoundFileContext)
        origin.call = captureOrigin?(context)
        #if DEBUG
            let allowsDebugWindowContextBuilder = name == MCPWindowToolName.contextBuilder && test_windowRunContextBuilderHandler != nil
        #else
            let allowsDebugWindowContextBuilder = false
        #endif
        if discovery == nil, !allowsDebugWindowContextBuilder, captureOrigin != nil, name != MCPWindowToolName.history, origin.call == nil,
           tabClientConnection(context.metadata) == nil
        {
            throw ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal
        }
        // Freeze the observer's input generation in the same turn, matching the physical-window
        // route. Later awaits must not borrow a newer generation.
        if name == MCPWindowToolName.agentSessionLink, let endpoint = origin.call?.endpoint {
            origin.waitInput = captureWaitInput?(endpoint)
        }
        return origin
    }

    /// Pin the original descriptor/catalog proof for the whole invocation. The existing runtime
    /// owns registration, cancellation and completion; a waiter never acquires a successor route.
    private nonisolated func executeIndependentReadInvocation(
        _ context: ToolInvocationContext,
        requiresBoundFileContext: Bool,
        origin: InvocationOrigin,
        validateInvocation: @escaping MCPToolInvocationValidator,
        body: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let network = ServerNetworkManager.shared
        // External control-plane tools never index under the caller's run, so they cannot
        // block that run's steering flush behind their own request, while retaining their
        // `owningRunID` so retiring their originating registration receipt still cancels them.
        let indexedRunID = MCPToolCapabilities.registersRunOwnedToolExecution(toolName: context.toolName)
            ? origin.runID
            : nil
        let bindingID = bindingID(for: context.metadata)
        let fileContextIsCurrent: @Sendable () -> Bool = { [self] in
            guard requiresBoundFileContext else { return true }
            guard let fileContext = origin.fileContext, let bindingID else { return false }
            return fileReadContextIsCurrent(fileContext, connectionID: bindingID)
        }
        #if DEBUG || EDIT_FLOW_PERF
            let lifecycleCorrelation = EditFlowPerf.currentLifecycleCorrelation
        #else
            let lifecycleCorrelation: EditFlowPerf.LifecycleCorrelation? = nil
        #endif
        guard !isClosing, let handle = catalogHandle,
              let dispatch = await network.captureWindowToolDispatchIdentity(
                  windowID: identity.routeID, catalogRegistrationHandle: handle
              ), !isClosing, catalogHandle == handle,
              dispatch.serverViewModelIdentity == ObjectIdentifier(self)
        else { throw ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal }
        let ownerIdentity = ObjectIdentifier(self)
        return try await toolExecutionRuntime.execute(
            .init(toolName: context.toolName, windowID: identity.routeID, context: context),
            ownerIdentity: ownerIdentity, indexedRunID: indexedRunID, owningRunID: origin.runID,
            waitCallOrigin: origin.waitInput, lifecycleCorrelation: lifecycleCorrelation,
            validateInvocation: { [self] invocation, routeID, owner in
                guard fileContextIsCurrent() else { return false }
                let valid = await independentReadInvocationIsCurrent(
                    invocation, dispatch: dispatch, routeID: routeID, owner: owner, validateInvocation: validateInvocation
                )
                return valid && fileContextIsCurrent()
            }, body: { [self] in
                let value = try await body()
                if requiresBoundFileContext {
                    guard await independentReadInvocationIsCurrent(
                        context, dispatch: dispatch, routeID: identity.routeID,
                        owner: ownerIdentity, validateInvocation: validateInvocation
                    ), fileContextIsCurrent() else { throw ServerNetworkManager.ToolDispatchAdmissionError.windowTerminal }
                }
                return value
            }
        )
    }

    private nonisolated func independentReadInvocationIsCurrent(
        _ invocation: ToolInvocationContext, dispatch: MCPWindowToolDispatchIdentity,
        routeID: Int, owner: ObjectIdentifier, validateInvocation: MCPToolInvocationValidator
    ) async -> Bool {
        guard !isClosing, catalogHandle == dispatch.catalogRegistrationHandle,
              routeID == identity.routeID, owner == ObjectIdentifier(self)
        else { return false }
        switch invocation.origin {
        case .network:
            // The canonical validator rechecks connection/policy currency after its route await.
            // Its invocation proof must be the same catalog/owner captured by this binding.
            guard let original = invocation.dispatchAuthorization?.windowIdentity,
                  original.windowID == dispatch.windowID,
                  original.windowStateIdentity == dispatch.windowStateIdentity,
                  original.serverViewModelIdentity == dispatch.serverViewModelIdentity,
                  original.catalogRegistrationHandle == dispatch.catalogRegistrationHandle,
                  await validateInvocation(invocation, routeID, owner)
            else { return false }
        case .trustedLocal:
            // Trusted local calls have no network authorization. They still cannot bypass the
            // original independent route/catalog generation, even when a test injects a validator.
            guard await validateInvocation(invocation, routeID, owner),
                  !isClosing, catalogHandle == dispatch.catalogRegistrationHandle,
                  await ServerNetworkManager.shared.isCurrentWindowToolDispatchIdentity(
                      dispatch, expectedServerViewModelIdentity: owner
                  )
            else { return false }
        }
        return !isClosing && catalogHandle == dispatch.catalogRegistrationHandle
    }
}
