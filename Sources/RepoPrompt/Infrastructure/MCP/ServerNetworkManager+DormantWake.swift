import Foundation
import MCP
import RepoPromptDomainRuntime
import RepoPromptMCPServer
import RepoPromptSettingsCore

extension ServerNetworkManager {
    struct DormantTarget {
        let host: MainWindowSceneHost
        let windowID: Int
        let workspaceID: UUID
        let instance: Int?

        @MainActor
        static func lookup(_ id: Int) -> Self? {
            guard let host = WindowStatesManager.shared.dormantHost(windowID: id),
                  let entry = host.savedEntry, let workspaceID = entry.workspaceID else { return nil }
            return Self(host: host, windowID: id, workspaceID: workspaceID, instance: entry.workspaceInstanceNumber)
        }
    }

    struct AwakenedRoute {
        let target: DormantTarget
        let hint: MCPServerViewModel.TabContextHint
        let catalog: MCPDomainToolRegistrationHandle
        let toolHandle: MCPDomainToolRegistrationHandle
        let policy: MCPToolPolicyAdmissionToken
        let deadline: MCPDomainAdmissionDeadline
        let toolName: String
    }

    private func permitsWake(_ target: DormantTarget, policy: MCPToolPolicyAdmissionToken) -> Bool {
        let id = policy.connectionID
        let current = effectivePolicyState(for: id)
        return isEnabledState && isCurrentToolPolicyAdmission(policy)
            && policy.runID == nil && !current.preassigned && current.purpose == .unknown
            && !current.restricted.contains(MCPGlobalToolName.bindContext)
            && (presentationWindowByConnection[id].map { $0 == target.windowID } ?? true)
            && permitsDormantAffinity(connectionID: id, workspaceID: target.workspaceID, instance: target.instance)
    }

    /// Only operations whose authority is independent of the absent window
    /// catalog can cause activation. In particular no run, polling, management
    /// or approval-dependent window tool can use this as a bootstrap grant.
    nonisolated static func admitsDormantRequest(
        toolName: String, arguments: [String: Value], windowID: Int
    ) -> Bool {
        switch toolName {
        case MCPGlobalToolName.bindContext:
            guard let request = try? WindowRoutingService.parseBindContextRequest(arguments),
                  request.op == .bind, request.windowID == windowID,
                  arguments["create_if_missing"] == nil || arguments["create_if_missing"]?.boolValue != nil,
                  arguments["tab_name"] == nil || arguments["tab_name"]?.stringValue != nil else { return false }
            return true
        case MCPWindowToolName.getFileTree:
            return ["files", "roots"].contains(arguments["type"]?.stringValue ?? "files")
        case MCPWindowToolName.readFile, MCPWindowToolName.search:
            let key = toolName == MCPWindowToolName.readFile ? "path" : "pattern"
            return arguments[key]?.stringValue?.isEmpty == false
        default:
            return false
        }
    }

    func wakeExplicitTarget(
        _ target: DormantTarget, toolName: String, arguments: [String: Value],
        token: MCPToolPolicyAdmissionToken?, generation: UInt64?, deadline: MCPDomainAdmissionDeadline?
    ) async -> AwakenedRoute? {
        guard let token, token.lifecycleGeneration == generation, let deadline,
              Self.admitsDormantRequest(toolName: toolName, arguments: arguments, windowID: target.windowID)
        else { return nil }
        let bind = toolName == MCPGlobalToolName.bindContext
        let global = bind ? try? await domainHost.resolve(toolName: toolName, scope: .application) : nil
        guard !bind || global != nil, permitsWake(target, policy: token), !Task.isCancelled else { return nil }
        let id = token.connectionID
        guard let state = await target.host.wakeForMCP(timeout: deadline.remaining(), authorized: { [self] in
            guard !Task.isCancelled, deadline.remaining() > .zero, toolsGloballyEnabled,
                  connectionLifecycleState.isLive(connectionID: id, generation: token.lifecycleGeneration),
                  connectionLifecycleState.policyGenerations[id, default: 0] == token.policyGeneration,
                  !ToolAvailabilityStore.shared.effectiveDisabledTools.contains(toolName),
                  WindowStatesManager.shared.sceneHosts.contains(where: { $0 === target.host })
            else { return false }
            if let live = target.host.readyState {
                return live.workspaceManager.activeWorkspaceID == target.workspaceID
            }
            return target.host.savedEntry?.workspaceID == target.workspaceID
                && target.host.savedEntry?.workspaceInstanceNumber == target.instance
        }), let catalog = await state.mcpServer.routeResources.catalogHandle,
        let binding = try? await bindingResolver.resolvePresentationWindowBinding(
            connectionID: id, requestedWindowID: target.windowID
        ), binding.windowID == target.windowID, binding.logicalContext.workspaceID == target.workspaceID,
        let resolved = try? await domainHost.resolve(
            toolName: toolName, scope: bind ? .application : .window(id: target.windowID)
        ), resolved.registrationHandle == (bind ? global?.registrationHandle : catalog)
        else { return nil }
        let route = AwakenedRoute(
            target: target,
            hint: .init(tabID: binding.logicalContext.tabID, workspaceID: target.workspaceID, windowID: target.windowID),
            catalog: catalog, toolHandle: resolved.registrationHandle, policy: token, deadline: deadline, toolName: toolName
        )
        guard await isCurrentWake(route) else { return nil }
        return route
    }

    func isCurrentWake(_ route: AwakenedRoute) async -> Bool {
        let target = route.target
        guard await AppDomainRuntimeComposition.shared.isActive(route.catalog),
              await MainActor.run(body: {
                  guard let state = WindowStatesManager.shared.mcpEnabledWindow(withID: target.windowID),
                        state === target.host.readyState, !state.isClosing, state.mcpServer.windowToolsAreRequested,
                        state.mcpServer.routeResources.catalogHandle == route.catalog,
                        !ToolAvailabilityStore.shared.effectiveDisabledTools.contains(route.toolName),
                        !state.workspaceManager.isSwitchingWorkspace,
                        let workspace = state.workspaceManager.activeWorkspace, workspace.id == target.workspaceID,
                        target.instance == nil || state.workspaceInstanceNumber(for: workspace.id) == target.instance
                  else { return false }
                  let active = workspace.composeTabs.first { $0.id == workspace.activeComposeTabID } ?? workspace.composeTabs.first
                  return active?.id == route.hint.tabID
              })
        else { return false }
        return !Task.isCancelled && route.deadline.remaining() > .zero && permitsWake(target, policy: route.policy)
    }
}
