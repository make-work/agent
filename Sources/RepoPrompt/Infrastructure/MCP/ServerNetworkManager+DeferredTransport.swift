import Darwin
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptMCPServer

extension ServerNetworkManager {
    /// Evidence for a single controller handoff. This holds no route, grant or host alive.
    struct DeferredTransport {
        struct Binding: Equatable {
            let writer: AgentSessionRuntimeStore.WriterIdentity
            let carrier: UUID?
            let worktrees: AgentSessionWorktreeBindingState

            init?(_ snapshot: MCPTabContextSnapshot?) {
                guard let snapshot, case let .captured(writer) = snapshot.modelWriterAtBinding else { return nil }
                self.writer = writer
                carrier = snapshot.savedCarrierSessionID
                worktrees = snapshot.worktreeBindingState
            }
        }

        struct SelfNoopOffer {
            let tool: MCP.Tool
            let inputs: MCPRunCatalogOfferInputs
            let expiresAt: Date?
            let response: RunCatalogListReceipt
            let restricted: Set<String>
            let additional: Set<String>
        }

        let selfNoop: SelfNoopOffer?
        let binding: Binding
        let policyID: UUID
        let route: AgentSessionLinkRunCatalogRouteToken
        let socket: RunCatalogSocketIncarnation
        let peer: MCPApprovalProcessIdentity
        let provider: MCPApprovalProcessIdentity
        let origin: UUID
        let role: AgentModelCatalog.TaskLabelKind?
        let allowsControl: Bool
    }

    func joinDeferredCleanup(_ receipt: MCPRunRoutingCleanupReceipt) async {
        guard receipt.managerIdentity == ObjectIdentifier(self), deferredCleanupWaiters[receipt.policyID] != nil else { return }
        #if DEBUG
            await receipt.routeOwner?.test_onDeferredCleanupJoin?()
        #endif
        guard deferredCleanupWaiters[receipt.policyID] != nil else { return }
        await withCheckedContinuation { deferredCleanupWaiters[receipt.policyID]?.append($0) }
    }

    func discardDeferredTransport(_ receipt: MCPRunRoutingCleanupReceipt) {
        guard receipt.managerIdentity == ObjectIdentifier(self) else { return }
        // Cancellation may arrive while capture is suspended on the route owner.
        receipt.markConsumed()
        if deferredTransports[receipt.runID]?.policyID == receipt.policyID {
            deferredTransports.removeValue(forKey: receipt.runID)
        }
    }

    func captureDeferredTransport(_ receipt: MCPRunRoutingCleanupReceipt) async -> DeferredTransport? {
        guard ownsRunRegistration(receipt),
              let client = AgentProviderKind.antigravity.mcpClientNameHint,
              runPolicyStateByRunID[receipt.runID]?.expectedAgentPIDsByClient[Self.clientStorageKey(client)] != nil,
              let route = await authoritativeRunCatalogRouteToken(for: receipt.runID),
              let owner = receipt.routeOwner,
              let binding = await MainActor.run(body: { () -> DeferredTransport.Binding? in
                  let endpoint = route.observerEndpoint
                  guard owner.registeredModelObserverEndpoint(
                      registration: receipt, connectionID: route.connectionID, workspaceID: endpoint.workspaceID, tabID: endpoint.tabID
                  ) == endpoint else { return nil }
                  return DeferredTransport.Binding(owner.runRouteBindings.tabContextByConnectionID[route.connectionID])
              }) else { return nil }
        #if DEBUG
            await owner.test_beforeDeferredTransportPublication?(receipt)
        #endif
        guard isCurrentCatalogRouteToken(route), ownsRunRegistration(receipt), route.routingAuthorityGeneration == receipt.routingAuthorityGeneration,
              let state = runPolicyStateByRunID[receipt.runID], state.purpose == .agentModeRun,
              let pids = state.expectedAgentPIDsByClient[Self.clientStorageKey(client)], pids.count == 1,
              let pid = pids.first, let provider = MCPApprovalProcessIdentity.read(pid: pid),
              let socket = runCatalogSocketIncarnation(for: route.connectionID),
              let peer = identityContextByConnection[route.connectionID]?.verifiedAgentHelper,
              runCleanupOwnershipByConnectionID[route.connectionID]?.policyID == receipt.policyID
        else { return nil }
        let transport = DeferredTransport(
            selfNoop: deferredSelfNoopOffer(route: route, socket: socket, state: state), binding: binding, policyID: receipt.policyID, route: route, socket: socket, peer: peer, provider: provider,
            origin: state.expectedAgentPIDOriginsByClient[Self.clientStorageKey(client)]?[pid] ?? receipt.policyID,
            role: state.taskLabelKind, allowsControl: state.allowsAgentExternalControlTools
        )
        return transportIsCurrent(transport, client: client) ? transport : nil
    }

    private func deferredSelfNoopOffer(
        route: AgentSessionLinkRunCatalogRouteToken, socket: RunCatalogSocketIncarnation, state: RunConnectionPolicyState
    ) -> DeferredTransport.SelfNoopOffer? {
        let definition = AgentSelfNoopTool.definition
        let tool = MCP.Tool(name: definition.name, description: definition.description, inputSchema: definition.inputSchema)
        guard isEnabledState, let observed = runCatalogObservationByRunID[route.runID],
              observed.origin == .completeList || observed.origin == .deferredSelfNoop,
              observed.routeToken == route, observed.projection.hasUnchangedOffer, observed.projection.containsReturnedTool(tool),
              let fence = observed.selfNoopFence, fence.live(at: Date()),
              let response = runCatalogListSuccessByConnectionID[route.connectionID], response.matches(socket, runID: route.runID),
              let inputs = observed.offerInputs, inputs.connectionIdentity == socket.connectionIdentity,
              inputs.policyRevision == state.admissionRevision, inputs.connectionPolicyRevision == (policyGenerationByConnectionID[route.connectionID] ?? 0),
              state.workspaceID == route.observerEndpoint.workspaceID, pendingPolicyApplicationIDByRunID[route.runID] == nil,
              pendingPolicyApplicationIDByConnectionID[route.connectionID] == nil else { return nil }
        return .init(
            tool: tool,
            inputs: inputs,
            expiresAt: fence.expiresAt,
            response: response,
            restricted: state.restrictedTools,
            additional: state.additionalTools ?? []
        )
    }

    /// The socket kept its list, not its authorization. Requalify the sole original definition
    /// against the newly committed policy. Never publish family readiness or extend its lifetime.
    func restoreDeferredSelfNoop(_ policy: ClientConnectionPolicy, client: String) async {
        guard let transport = policy.deferredTransport, let offer = transport.selfNoop,
              let runID = policy.runID, runCatalogObservationByRunID[runID] == nil,
              offer.restricted == policy.restrictedTools, offer.additional == (policy.additionalTools ?? []),
              let route = await authoritativeRunCatalogRouteToken(for: runID), route.hasSameClientIncarnation(as: transport.route),
              let inputs = await runCatalogOfferInputs(route: route, sessionScopedAdvertisementClock: true), offer.inputs.matchesSelfNoopClient(inputs),
              let live = await liveSelfNoopDefinition(route: route), live.tool == offer.tool,
              let revalidatedInputs = await runCatalogOfferInputs(route: route, sessionScopedAdvertisementClock: true),
              revalidatedInputs.matchesLiveSelfNoopSample(inputs),
              let state = runPolicyStateByRunID[runID], state.cleanupReceipt == policy.cleanupReceipt,
              state.workspaceID == route.observerEndpoint.workspaceID, state.restrictedTools == offer.restricted,
              (state.additionalTools ?? []) == offer.additional, state.taskLabelKind == transport.role,
              state.allowsAgentExternalControlTools == transport.allowsControl, state.purpose == .agentModeRun,
              runCatalogListSuccessByConnectionID[route.connectionID] == offer.response,
              deferredRegistrationIsCurrent(policy, client: client), isCurrentCatalogRouteToken(route),
              isEnabledState,
              revalidatedInputs.sessionAdvertisementRevision == Self.sessionCatalogAdvertisementRevision(for: route.observerEndpoint.sessionID),
              pendingPolicyApplicationIDByRunID[runID] == nil, pendingPolicyApplicationIDByConnectionID[route.connectionID] == nil,
              runCatalogObservationByRunID[runID] == nil else { return }
        let expiry = [offer.expiresAt, live.expiresAt].compactMap(\.self).min()
        guard expiry.map({ Date() < $0 }) ?? true else { return }
        let projection = prepareRunCatalogObservation(
            runID: runID, routeToken: route, hasAgentSessionLink: nil, hasActiveOutboundLink: true,
            deferredSelfNoop: offer.tool, offerInputs: revalidatedInputs, offerExpiresAt: expiry, origin: .deferredSelfNoop
        )
        await deliverRunCatalogObservation(projection)
    }

    func deferredRegistrationIsCurrent(_ policy: ClientConnectionPolicy, client: String) -> Bool {
        guard let transport = policy.deferredTransport else { return true }
        let key = Self.clientStorageKey(client)
        let pid = transport.provider.pid
        guard let registration = policy.cleanupReceipt, ownsRunRegistration(registration),
              let state = runPolicyStateByRunID[registration.runID],
              state.expectedAgentPIDsByClient[key] == [pid], state.expectedAgentPIDOriginsByClient[key]?[pid] == transport.origin
        else { return false }
        return transportIsCurrent(transport, client: client)
    }

    func transportIsCurrent(_ transport: DeferredTransport, client: String) -> Bool {
        let id = transport.socket.connectionID
        return !Task.isCancelled && runCatalogSocketIsCurrent(transport.socket)
            && connectionLifecycleState.isLive(connectionID: id, generation: transport.route.connectionLifecycleGeneration)
            && MCPClientIdentity.sameFamily(client, AgentProviderKind.antigravity.mcpClientNameHint)
            && MCPClientIdentity.sameFamily(identityContextByConnection[id]?.clientName, client)
            && identityContextByConnection[id]?.verifiedAgentHelper == transport.peer
            && bootstrapObservedPeerPIDByConnectionID[id] == Int(transport.peer.pid)
            && MCPApprovalProcessIdentity.read(pid: transport.peer.pid) == transport.peer
            && MCPApprovalProcessIdentity.read(pid: transport.provider.pid) == transport.provider
            && isAncestor(expectedPIDs: [transport.provider.pid], ofPid: transport.peer.pid)
    }
}
