import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

/// The UI-owned portion of a catalog sample. Never includes grants from the link authority.
struct MCPCatalogRoleInputs {
    private struct SessionActorRoleSnapshot: Sendable {
        let bootstrapState: AgentSessionOverseerBootstrapState?
        let transientRefusal: Bool
        let globalOverseer: Bool
        let holdsLiveScope: Bool
        let wakeResolution: WindowStatesManager.SelfConfigureWakeResolution
    }

    let bootstrapState: AgentSessionOverseerBootstrapState?
    let transientRefusal: Bool
    let oversightEnabled: Bool
    let globalOverseer: Bool
    let holdsLiveScope: Bool
    let canConfigureOwnWake: Bool

    init(endpoint: DomainAgentSessionLinkEndpointIdentity, runID: UUID, disabledTools: Set<String>? = nil) async {
        let disabled = disabledTools ?? ToolAvailability.disabledToolsSnapshot()
        oversightEnabled = !disabled.contains(MCPWindowToolName.agentSessionLink)
        let sampled = await AgentSessionActor.run {
            let bridge = AgentSessionLinkRuntimeBridge.shared
            return SessionActorRoleSnapshot(
                bootstrapState: bridge.overseerBootstrapState(for: endpoint),
                transientRefusal: bridge.overseerBootstrapRefusal(for: endpoint)?.isPermanent == false,
                globalOverseer: OverseerAuthorizationEngine.current.listsFullOversightSurface,
                holdsLiveScope: bridge.delegationScopes.hasLiveScopeForCatalog(grantedTo: endpoint.sessionID),
                wakeResolution: WindowStatesManager.canListSelfConfigureWakeOnSessionActor(for: endpoint, runID: runID)
            )
        }
        bootstrapState = sampled.bootstrapState
        transientRefusal = sampled.transientRefusal
        globalOverseer = sampled.globalOverseer
        holdsLiveScope = sampled.holdsLiveScope
        switch sampled.wakeResolution {
        case let .resolved(allowed):
            canConfigureOwnWake = allowed
        case .needsDebugFallback:
            #if DEBUG
                canConfigureOwnWake = await WindowStatesManager.canListSelfConfigureWakeDebugFallback(for: endpoint, runID: runID)
            #else
                canConfigureOwnWake = false
            #endif
        }
    }
}

/// One revocable publication from the original host's final policy check. Only the first
/// tools/list and its handshake warmup can use it. Never used for execution or route admission.
final class MCPStartupCatalog {
    let id = UUID()
    let socket: ServerNetworkManager.RunCatalogSocketIncarnation
    let policyID: UUID
    let admissionRevision: UUID
    let binding: ServerNetworkManager.DeferredTransport.Binding
    let attemptID: UUID?
    let ownerID: ObjectIdentifier
    let route: AgentSessionLinkRunCatalogRouteToken
    let advertisementRevision: UInt64
    let disabled: Set<String>
    let scopeExpiry: Date?
    let roles: MCPCatalogRoleInputs
    let support: MCPRouteToolSupport
    let handle: MCPDomainToolRegistrationHandle
    let generation: UInt64

    init?(
        socket: ServerNetworkManager.RunCatalogSocketIncarnation, receipt: MCPRunRoutingCleanupReceipt,
        admissionRevision: UUID, context: MCPTabContextSnapshot,
        endpoint: DomainAgentSessionLinkEndpointIdentity, support: MCPRouteToolSupport,
        handle: MCPDomainToolRegistrationHandle, generation: UInt64
    ) async {
        guard let binding = ServerNetworkManager.DeferredTransport.Binding(context), let ownerID = context.routeOwnerIdentity else { return nil }
        self.binding = binding
        self.ownerID = ownerID
        attemptID = context.runAttemptIDAtBinding
        self.admissionRevision = admissionRevision
        self.socket = socket
        policyID = receipt.policyID
        route = .init(
            runID: receipt.runID, observerEndpoint: endpoint, connectionID: socket.connectionID,
            routingAuthorityGeneration: receipt.routingAuthorityGeneration, connectionLifecycleGeneration: socket.lifecycleGeneration
        )
        self.support = support
        self.handle = handle
        self.generation = generation
        advertisementRevision = ServerNetworkManager.catalogAdvertisementRevision
        let disabled = await ToolAvailability.disabledTools()
        self.disabled = disabled
        scopeExpiry = await ServerNetworkManager.runCatalogScopeOfferExpiry(grantedTo: endpoint.sessionID)
        roles = await MCPCatalogRoleInputs(endpoint: endpoint, runID: receipt.runID, disabledTools: disabled)
    }

    func matches(_ bindings: MCPRunRouteBindings, connectionID: UUID) -> Bool {
        let endpoint = route.observerEndpoint
        guard bindings.hasCurrentMapping(runID: route.runID, connectionID: connectionID, expectedTabID: endpoint.tabID),
              bindings.cleanupOwnership(for: connectionID)?.policyID == policyID,
              let tab = bindings.tabContextByConnectionID[connectionID] else { return false }
        return tab.routeOwnerIdentity == ownerID && tab.windowID == endpoint.windowID && tab.workspaceID == endpoint.workspaceID
            && tab.activeAgentSessionID == endpoint.sessionID && tab.runAttemptIDAtBinding == attemptID
            && ServerNetworkManager.DeferredTransport.Binding(tab) == binding
    }

    func hasActiveCatalog() async -> Bool {
        let runtime = AppDomainRuntimeComposition.shared.runtime
        guard let descriptor = await runtime.routingCoordinator.windowDescriptor(windowID: route.observerEndpoint.windowID),
              descriptor.generation == generation, !descriptor.isClosing else { return false }
        return await runtime.toolRegistry.isActive(handle)
    }
}

extension MCPHostRouteResources {
    func publishStartupCatalog(receipt: MCPRunRoutingCleanupReceipt, socket: ServerNetworkManager.RunCatalogSocketIncarnation, admissionRevision: UUID) async {
        guard identity.kind == .independent, receipt.providerContextResolver != nil,
              let handle = catalogHandle, let support = catalogRouteToolSupport,
              let descriptor, !descriptor.isClosing,
              let context = runRouteBindings.tabContextByConnectionID[socket.connectionID], let workspaceID = context.workspaceID,
              let endpoint = registeredModelObserverEndpoint(
                  registration: receipt, connectionID: socket.connectionID, workspaceID: workspaceID, tabID: context.tabID
              ),
              let sample = await MCPStartupCatalog(
                  socket: socket, receipt: receipt, admissionRevision: admissionRevision, context: context,
                  endpoint: endpoint, support: support, handle: handle, generation: descriptor.generation
              )
        else { return }
        guard !isClosing, receipt.routeOwner === self, !receipt.isConsumed,
              sample.matches(runRouteBindings, connectionID: socket.connectionID)
        else { return }
        AgentSessionRuntimeStore.shared.observeStartupWriter(sessionID: endpoint.sessionID) { [weak runRouteBindings, weak sample] in
            guard let sample else { return }
            runRouteBindings?.withdraw(sample)
        }
        runRouteBindings.startupCatalogs.withLock { $0[socket.connectionID] = sample }
    }
}

extension ServerNetworkManager {
    func startupCatalog(for socket: RunCatalogSocketIncarnation) -> MCPStartupCatalog? {
        let connectionID = socket.connectionID
        guard let current = cachedModelRunRoute(connectionID: connectionID),
              runCatalogListSuccessByConnectionID[connectionID]?.matches(socket, runID: current.runID) != true,
              let state = runPolicyStateByRunID[current.runID],
              let receipt = state.cleanupReceipt, let owner = receipt.routeOwner,
              let sample = owner.runRouteBindings.startupCatalogs.withLock({ $0[connectionID] }),
              runCleanupOwnershipByConnectionID[connectionID]?.policyID == sample.policyID,
              sample.admissionRevision == state.admissionRevision,
              sample.socket == socket, sample.policyID == receipt.policyID, sample.route.runID == current.runID,
              sample.route.observerEndpoint.workspaceID == current.workspaceID,
              sample.advertisementRevision == Self.catalogAdvertisementRevision,
              sample.scopeExpiry.map({ Date() < $0 }) ?? true,
              sample.handle.registryID == domainHost.registry.registryID,
              domainHost.registry === AppDomainRuntimeComposition.shared.runtime.toolRegistry,
              ownsRunRegistration(receipt), runCatalogSocketIsCurrent(socket), isCurrentCatalogRouteToken(sample.route)
        else { return nil }
        return sample
    }
}
