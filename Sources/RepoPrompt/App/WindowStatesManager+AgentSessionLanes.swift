import Foundation
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime

// Main-actor window helpers and async forwarders for oversight lane lifecycle.
//
// Runtime-domain lane host logic (`canonicalLaneHost`, `AgentSessionLaneRetirement`,
// `AgentSessionLinkRuntimeHost` / `AgentSessionLinkPresentationHost` conformances) lives in
// `AgentSessionLinksHostCoordinator`. Methods here touch only `@MainActor` window/workspace state,
// `AgentSessionDirectory`, `MCPRoutingInventory`, or `await` into `agentSessionLinksHost`.

extension WindowStatesManager {
    func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
        guard !isTerminating else { return false }
        if agentRuntimeStore.directory.uniqueEntry(forSessionID: sessionID)?.createdByOverseerSessionID == creatorSessionID {
            return true
        }
        return allWindows.contains { window in
            !window.isClosing && window.agentModeViewModel.agentSessionLinkWasCreatedBy(
                sessionID: sessionID, creatorSessionID: creatorSessionID
            )
        }
    }

    func agentSessionLinkHasActiveChildSessions(parentSessionID: UUID) -> Bool {
        guard !isTerminating else { return true }
        return AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
            of: parentSessionID, in: agentSessionLinkMainActorLiveChildRetirementRecords()
        )
    }

    private func agentSessionLinkMainActorLiveChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
        let liveWindows = allWindows.filter { !$0.isClosing }
        let liveWindowScopeIDs = Set(liveWindows.map {
            $0.agentModeViewModel.w25_runtimeScopeID ?? $0.agentModeViewModel.runtimeHost.scope.id
        })
        let directoryRecords = agentRuntimeStore.directory.snapshot.entriesByKey.values.compactMap { entry -> AgentSessionLaneChildRetirementRecord? in
            guard !liveWindowScopeIDs.contains(entry.scopeID),
                  let sessionID = entry.sessionID
            else { return nil }
            let blocks = entry.runState.isActive || entry.isRetiring || entry.hasPendingInteraction
            return AgentSessionLaneChildRetirementRecord(
                sessionID: sessionID,
                parentSessionID: entry.parentSessionID,
                blocksRetirement: blocks,
                source: entry.hasLoadedPersistedState ? .hydratedSession : .unhydratedSession
            )
        }
        let localRecords = liveWindows.flatMap {
            $0.agentModeViewModel.agentSessionLinkChildRetirementRecords()
        }
        return directoryRecords + localRecords
    }

    func agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: UUID) async -> Bool {
        await agentSessionLinksHost.agentSessionLinkHasPersistedActiveChildSessions(parentSessionID: parentSessionID)
    }

    func agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: DomainAgentSessionLinkEndpointIdentity) async -> Bool {
        await agentSessionLinksHost.agentSessionLinkHasBlockingPersistedLaneDescendants(endpoint: endpoint)
    }

    func agentSessionLinkBindingCount(sessionID: UUID) -> Int {
        agentSessionLinkBindingCounts(sessionIDs: [sessionID]).counts[sessionID, default: 0]
    }

    /// Counts every requested session in one physical-window walk via `MCPRoutingInventory`.
    func agentSessionLinkBindingCounts(sessionIDs: Set<UUID>) -> (counts: [UUID: Int], tabVisits: Int) {
        AgentSessionLaneBindingCensus.bindingCounts(in: routingInventory.snapshot, sessionIDs: sessionIDs)
    }

    #if DEBUG
        func test_setBindingCensusObserver(_ observer: ((Set<UUID>, Int) -> Void)?) {
            AgentSessionLaneBindingCensus.setObserver(observer)
        }
    #endif

    func agentSessionLinkClaimLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity) -> UUID? {
        guard !isTerminating else { return nil }
        if let entry = agentRuntimeStore.directory.uniqueEntry(
            forSessionID: endpoint.sessionID,
            workspaceID: endpoint.workspaceID
        ), entry.tabID == endpoint.tabID, !entry.runState.isActive, !entry.isRetiring,
            !workspaceActivityCoordinator.hasPresentedComposeTab(
                workspaceID: endpoint.workspaceID, tabIDs: [endpoint.tabID]
            )
        {
            return workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
        }
        #if DEBUG
            guard let window = window(withID: endpoint.windowID),
                  !window.isClosing,
                  window.workspaceManager.activeWorkspace?.id == endpoint.workspaceID,
                  window.workspaceManager.activeWorkspace?.composeTabs.contains(where: {
                      $0.id == endpoint.tabID && $0.activeAgentSessionID == endpoint.sessionID
                  }) == true
            else { return nil }
            return workspaceActivityCoordinator.claimLaneRetirement(workspaceID: endpoint.workspaceID)
        #else
            return nil
        #endif
    }

    func agentSessionLinkReleaseLaneRetirement(endpoint: DomainAgentSessionLinkEndpointIdentity, claimID: UUID) {
        workspaceActivityCoordinator.releaseLaneRetirement(workspaceID: endpoint.workspaceID, claimID: claimID)
    }

    func agentSessionLinkCreateLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        try await agentSessionLinksHost.agentSessionLinkCreateLane(
            destinationWindowID: destinationWindowID,
            workspaceID: workspaceID,
            creatorSessionID: creatorSessionID,
            sessionName: sessionName,
            selection: selection,
            workflow: workflow
        )
    }

    /// `@MainActor` local-window lane creation helper invoked asynchronously by `AgentSessionLinksHostCoordinator`.
    func createLocalWindowOversightLane(
        destinationWindowID: Int,
        workspaceID: UUID,
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil
    ) async throws -> AgentSessionLaneHostCreationOutcome {
        guard !isTerminating,
              let window = window(withID: destinationWindowID),
              !window.isClosing,
              window.workspaceManager.activeWorkspaceID == workspaceID,
              window.workspaceManager.activeWorkspace?.id == workspaceID
        else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        let outcome = try await window.agentModeViewModel.mcpCreateOversightLane(
            creatorSessionID: creatorSessionID,
            sessionName: sessionName,
            selection: selection,
            workflow: workflow,
            expectedWorkspaceID: workspaceID
        )
        switch outcome {
        case let .created(sessionID, tabID, bindingToken):
            return .created(sessionID: sessionID, tabID: tabID, bindingToken: bindingToken)
        case let .creationIncomplete(sessionID, tabID):
            return .creationIncomplete(sessionID: sessionID, tabID: tabID)
        }
    }

    func agentSessionLinkRetireLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        isStillRetirable: @escaping @MainActor () -> Bool
    ) async -> Bool {
        if await agentSessionLinksHost.hasCanonicalLaneRetirement(for: endpoint) {
            guard isStillRetirable() else { return false }
            return await agentSessionLinksHost.agentSessionLinkRetireLane(
                endpoint: endpoint,
                commit: commit,
                isStillRetirable: { true }
            )
        }
        guard !isTerminating,
              let window = window(withID: endpoint.windowID),
              !window.isClosing,
              window.workspaceManager.activeWorkspaceID == endpoint.workspaceID,
              await agentSessionLinksHost.observerEndpointMatches(endpoint)
        else { return false }
        let persisted: [AgentSessionLaneChildRetirementRecord]
        do { persisted = try await agentSessionLinkPersistedChildRetirementRecords() }
        catch { return false }
        let descendants = AgentSessionLaneChildRetirementRecord.descendantIDs(
            of: endpoint.sessionID,
            in: AgentSessionLaneChildRetirementRecord.merge(
                live: agentSessionLinkMainActorLiveChildRetirementRecords(),
                persisted: persisted
            )
        )
        return await retireLocalWindowLane(
            endpoint: endpoint,
            commit: commit,
            persisted: persisted,
            descendants: descendants,
            isStillRetirable: isStillRetirable
        )
    }

    /// `@MainActor` local-window lane retirement + inactive peer workspace reconciliation.
    func retireLocalWindowLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        persisted: [AgentSessionLaneChildRetirementRecord],
        descendants: Set<UUID>,
        isStillRetirable: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard !isTerminating,
              let window = window(withID: endpoint.windowID),
              !window.isClosing,
              window.workspaceManager.activeWorkspaceID == endpoint.workspaceID
        else { return false }
        let subtreeIsRetirable: @MainActor () -> Bool = { [weak self, weak window] in
            guard let self, let window, !self.isTerminating, !window.isClosing, isStillRetirable() else { return false }
            let records = AgentSessionLaneChildRetirementRecord.merge(
                live: agentSessionLinkMainActorLiveChildRetirementRecords(),
                persisted: persisted
            )
            guard !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(of: endpoint.sessionID, in: records),
                  AgentSessionLaneChildRetirementRecord.descendantIDs(of: endpoint.sessionID, in: records) == descendants
            else { return false }
            // Cascade removal owns only this window's bindings. Other active owners must keep their tabs.
            let bindingCounts = agentSessionLinkBindingCounts(sessionIDs: descendants).counts
            for peer in allWindows where !peer.isClosing {
                for workspace in peer.workspaceManager.workspaces {
                    for tab in workspace.composeTabs {
                        guard let sessionID = tab.activeAgentSessionID, descendants.contains(sessionID) else { continue }
                        guard workspace.id == endpoint.workspaceID,
                              bindingCounts[sessionID, default: 0] == 1,
                              peer === window || (!workspace.isEphemeral && peer.workspaceManager.activeWorkspaceID != workspace.id)
                        else { return false }
                    }
                }
            }
            return true
        }
        var removedTabIDs: Set<UUID> = []
        let retired = await window.agentModeViewModel.agentSessionLinkRetireLane(
            endpoint: endpoint,
            commit: commit,
            isStillRetirable: subtreeIsRetirable,
            descendantSessionIDs: descendants,
            didStash: { removedTabIDs = $0 }
        )
        guard retired else { return false }
        guard commit else { return true }
        guard let workspace = window.workspaceManager.activeWorkspace,
              workspace.stashedTabs.contains(where: { $0.tab.id == endpoint.tabID })
        else { return false }
        let stashedSubtree = workspace.stashedTabs.filter { removedTabIDs.contains($0.tab.id) }

        // The bridge holds the workspace activation claim. Reconcile the whole stashed subtree
        // before a peer can activate its old projection.
        for peer in allWindows where peer !== window && !peer.isClosing {
            let manager = peer.workspaceManager
            var projected = manager.workspaces
            var changed = false
            for index in projected.indices where projected[index].id == endpoint.workspaceID
                && manager.activeWorkspaceID != endpoint.workspaceID
            {
                for stashed in stashedSubtree {
                    guard let tabIndex = projected[index].composeTabs.firstIndex(where: {
                        $0.id == stashed.tab.id && $0.activeAgentSessionID == stashed.tab.activeAgentSessionID
                    }) else { continue }
                    projected[index].composeTabs.remove(at: tabIndex)
                    if let stashedIndex = projected[index].stashedTabs.firstIndex(where: {
                        $0.tab.id == stashed.tab.id
                    }) {
                        projected[index].stashedTabs[stashedIndex] = stashed
                    } else {
                        projected[index].stashedTabs.append(stashed)
                    }
                    if projected[index].activeComposeTabID == stashed.tab.id {
                        projected[index].activeComposeTabID = projected[index].composeTabs.first?.id
                    }
                    changed = true
                }
            }
            if changed { manager.workspaces = projected }
        }
        return true
    }

    private func agentSessionLinkPersistedChildRetirementRecords() async throws -> [AgentSessionLaneChildRetirementRecord] {
        var visited: Set<UUID> = []
        var records: [AgentSessionLaneChildRetirementRecord] = []
        for window in allWindows where !window.isClosing {
            for workspace in window.workspaceManager.workspaces where visited.insert(workspace.id).inserted {
                try await records.append(contentsOf: AgentSessionDataService.shared.persistedChildRetirementRecords(
                    workspace: workspace
                ))
            }
        }
        return records
    }

    func agentSessionLinkLaneCreatorLabel(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        guard !isTerminating,
              let window = window(withID: endpoint.windowID),
              !window.isClosing
        else { return nil }
        return window.agentModeViewModel.agentSessionLinkLaneCreatorLabel(for: endpoint)
    }
}
