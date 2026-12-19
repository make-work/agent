import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptMCPServer

/// Completed deferred turns normally consume their policy and remove their mapping. Neither
/// absence is failure evidence. Only Antigravity currently retains a verified session-bound
/// transport for adoption by the next lease. Pre-prompt providers instead fail startup when
/// releaseWhenRouted fails; an armed policy alone cannot prove a lost connection.
enum ACPDeferredRouteRecovery {
    struct Evidence {
        let writer: AgentSessionRuntimeStore.WriterIdentity
        let policyID: UUID
        let providerPID: Int32
        let route: AgentSessionLinkRunCatalogRouteToken

        func matches(_ process: MCPRunRoutingProcessRegistration, writer: AgentSessionRuntimeStore.WriterIdentity, tabID: UUID) -> Bool {
            let receipt = process.receipt
            let endpoint = route.observerEndpoint
            return self.writer == writer && endpoint.workspaceID == writer.workspaceID
                && endpoint.sessionID == writer.sessionID && endpoint.tabID == tabID
                && endpoint.persistentBindingGeneration == writer.restoration.bindingIdentity.generation
                && endpoint.bindingTransitionGeneration == writer.restoration.bindingTransitionGeneration
                && endpoint.windowID == receipt.routeID && route.runID == receipt.runID
                && route.routingAuthorityGeneration == receipt.routingAuthorityGeneration
                && policyID == receipt.policyID && providerPID == process.pid && receipt.isConsumed
        }
    }

    static func droppedTransport(runID: UUID) async -> Evidence? {
        await droppedTransport(runID: runID, network: .shared)
    }

    /// Read the single retained transport and the physical connection fence together. A live
    /// connection with a stale catalog, a server restart, or a successor policy is not a drop.
    static func droppedTransport(runID: UUID, network: isolated ServerNetworkManager) -> Evidence? {
        guard let transport = network.deferredTransports[runID],
              network.deferredCleanupWaiters[transport.policyID] == nil,
              network.runPolicyStateByRunID[runID] == nil,
              network.pendingPolicyApplicationIDByRunID[runID] == nil,
              network.isRunningState, network.isEnabledState,
              network.lifecycleGeneration == transport.route.connectionLifecycleGeneration,
              !network.hasLiveProviderInputConnection(transport.route),
              MCPApprovalProcessIdentity.read(pid: transport.provider.pid) == transport.provider else { return nil }
        return Evidence(writer: transport.binding.writer, policyID: transport.policyID, providerPID: transport.provider.pid, route: transport.route)
    }
}
