import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptAIContracts
import RepoPromptDomainRuntime
import RepoPromptWorkspaceContext

/// A fresh lane has already published its durable tab binding. The idempotency key must be spent
/// even if subsequent hydration or lifecycle validation cannot complete.
struct AgentSessionLanePublishedFailure: Error {
    let sessionID: UUID
    let tabID: UUID
}

extension AgentModeViewModel {
    func agentSessionLinkWasCreatedBy(sessionID: UUID, creatorSessionID: UUID) -> Bool {
        ownerValidatedSessionIndex[sessionID]?.createdByOverseerSessionID == creatorSessionID
            || sidebarLiveSessionSnapshots().values.contains {
                $0.activeAgentSessionID == sessionID
                    && $0.createdByOverseerSessionID == creatorSessionID
            }
    }

    func agentSessionLinkChildRetirementRecords() -> [AgentSessionLaneChildRetirementRecord] {
        let indexEntries = ownerValidatedSessionIndex
        let liveTabIDs = Set(w25_tabSessionSnapshotsByTabID.keys)
            .union(w25_cachedSessionsByTabID.keys)
            .union(runtimeHost.w25SnapshotCache.withLock { $0.tabSnapshots.keys })
            .union(runtimeHost.w25SnapshotCache.withLock { $0.sessionsByTabID.keys })
        let liveSnapshots = liveTabIDs.compactMap { tabID in
            w25_liveTabSnapshot(for: tabID)
        }
        let loadedSessionIDs = Set(liveSnapshots.filter(\.hasLoadedPersistedState).compactMap(\.activeAgentSessionID))
        var records = indexEntries.values.filter { !loadedSessionIDs.contains($0.id) }.map { entry in
            AgentSessionLaneChildRetirementRecord(
                sessionID: entry.id, parentSessionID: entry.parentSessionID,
                blocksRetirement: entry.lastRunStateRaw.flatMap(AgentSessionRunState.init(rawValue:))?.isActive ?? true,
                source: .sessionIndex
            )
        }
        for snapshot in liveSnapshots {
            guard let sessionID = snapshot.activeAgentSessionID else { continue }
            let indexed = indexEntries[sessionID]
            records.append(.init(
                sessionID: sessionID,
                parentSessionID: snapshot.hasLoadedPersistedState ? snapshot.parentSessionID : snapshot.parentSessionID ?? indexed?.parentSessionID,
                blocksRetirement: !snapshot.isLaneQuiescent,
                source: snapshot.hasLoadedPersistedState ? .hydratedSession : .unhydratedSession
            ))
        }
        return records
    }

    enum MCPOversightLaneCreationOutcome: Equatable {
        case created(sessionID: UUID, tabID: UUID, bindingToken: AgentSessionRestorationBindingToken)
        case creationIncomplete(sessionID: UUID, tabID: UUID)
    }

    /// Creates a user-visible, top-level session without MCP ownership or a provider turn. The
    /// caller may establish an oversight link only after `.created` proves the first payload save.
    func mcpCreateOversightLane(
        creatorSessionID: UUID,
        sessionName: String?,
        selection: AgentSessionLanePolicy.RoleSelection,
        workflow: AgentWorkflowDefinition? = nil,
        expectedWorkspaceID: UUID
    ) async throws -> MCPOversightLaneCreationOutcome {
        guard workspaceManager?.activeWorkspaceID == expectedWorkspaceID,
              workspaceManager?.activeWorkspace?.id == expectedWorkspaceID
        else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        // Scope-only: guardrails of every scope the creator belongs to, and auto-join stamping.
        let host = runtimeHost
        let spawnAdmission = try await host.w25AdmitOversightLaneSpawn(creatorSessionID: creatorSessionID)
        do {
            let outcome = try await createTopLevelSessionWithoutActivation(
                creatorSessionID: creatorSessionID, sessionName: sessionName, selection: selection,
                expectedWorkspaceID: expectedWorkspaceID,
                creationKind: .oversightLane(creatorSessionID: creatorSessionID, workflow: workflow),
                spawnAdmission: spawnAdmission
            )
            await host.w25FinishOversightLaneSpawn(spawnAdmission)
            return outcome
        } catch {
            await host.w25FinishOversightLaneSpawn(spawnAdmission)
            throw error
        }
    }

    /// Human creation shares durable admission and first-save fencing, but receives no MCP control,
    /// delegation admission, creator stamp, or auto-join. It never activates the new tab.
    func createHumanSessionWithoutActivation(
        sessionName: String?, selection: AgentSessionLanePolicy.RoleSelection, expectedWorkspaceID: UUID
    ) async throws -> MCPOversightLaneCreationOutcome {
        guard workspaceManager?.activeWorkspaceID == expectedWorkspaceID,
              workspaceManager?.activeWorkspace?.id == expectedWorkspaceID
        else {
            throw AgentSessionLaneDestinationFailure.destinationChanged
        }
        do {
            return try await createTopLevelSessionWithoutActivation(
                creatorSessionID: nil, sessionName: sessionName, selection: selection,
                expectedWorkspaceID: expectedWorkspaceID, creationKind: .human, spawnAdmission: nil
            )
        } catch let AgentSessionLaneDestinationFailure.admissionRejected(failure) {
            // A partial binding save may already have spent this identity even when no usable
            // target returned. Preserve it rather than making a second allocation on retry.
            if let retained = failure.retainedAdmission {
                return .creationIncomplete(sessionID: retained.identity.sessionID, tabID: retained.identity.tabID)
            }
            throw AgentSessionLaneDestinationFailure.admissionRejected(failure)
        }
    }

    private func createTopLevelSessionWithoutActivation(
        creatorSessionID: UUID?, sessionName: String?, selection: AgentSessionLanePolicy.RoleSelection,
        expectedWorkspaceID: UUID, creationKind: MCPSessionCreationKind,
        spawnAdmission: DelegationSpawnAdmission.Admission?
    ) async throws -> MCPOversightLaneCreationOutcome {
        let target: MCPSessionTarget
        do {
            target = try await mcpResolveOrCreateSessionTarget(
                tabID: nil,
                sessionID: nil,
                createIfNeeded: true,
                sessionName: sessionName,
                parentSessionID: nil,
                inheritWorktreeBindings: false,
                expectedWorkspaceID: expectedWorkspaceID,
                creationKind: creationKind
            )
        } catch let published as AgentSessionLanePublishedFailure {
            return .creationIncomplete(sessionID: published.sessionID, tabID: published.tabID)
        } catch let failure as AgentSessionLaneAdmissionFailure {
            throw AgentSessionLaneDestinationFailure.admissionRejected(failure)
        } catch let MCPError.internalError(detail) {
            // Every internal error on this path is app-authored (binding admission, workspace or
            // prompt-manager availability), so the reason reaches the caller instead of a type name.
            throw AgentSessionLaneDestinationFailure.creationRejected(
                String((detail ?? "Lane session creation was refused before allocation.").prefix(400))
            )
        } catch let MCPError.invalidParams(detail) {
            throw AgentSessionLaneDestinationFailure.creationRejected(
                String((detail ?? "Lane session creation was refused before allocation.").prefix(400))
            )
        }
        guard let sessionID = target.sessionID ?? target.recoveryClaim?.identity.sessionID else {
            throw MCPError.internalError("The new lane has no session ID.")
        }
        // A published lane keeps its visible identity even if configuration or persistence fails.
        // Accept the provisional admission rather than invoking MCP's discard/delete recovery path.
        mcpAcceptSessionTarget(target)
        // Acceptance settles the recovery claim. Subsequent configuration checks must use the
        // claimless exact lifecycle identity, not ask a settled claim to still be provisional.
        let settledTarget = MCPSessionTarget(
            tabID: target.tabID, sessionID: target.sessionID,
            origin: .existingSession, lifecycleIdentity: target.lifecycleIdentity,
            creationHandle: target.creationHandle
        )
        let incomplete: MCPOversightLaneCreationOutcome = .creationIncomplete(
            sessionID: sessionID,
            tabID: target.tabID
        )
        let host = runtimeHost
        guard await host.w25ValidateNewLaneProvenance(
            tabID: target.tabID,
            sessionID: sessionID,
            creatorSessionID: creatorSessionID
        ) else {
            failSessionCreation(target.creationHandle, message: "This lane changed before its initial configuration completed.")
            return incomplete
        }

        do {
            try await requireCurrentMCPWorkspaceTarget(settledTarget, expectedWorkspaceID: expectedWorkspaceID)
            let isCurrentCreation = target.creationHandle.map { freshSessionCreationIsCurrent($0) } ?? false
            try await host.w25RequireSessionConfigurationAdmission(
                tabID: target.tabID,
                creationHandle: target.creationHandle,
                requireCurrentCreation: { handle in
                    try host.w25RequireCurrentCreationPreparationSync(handle, isCurrentCreation: isCurrentCreation)
                },
                admitCommand: { sessionID, requirement in
                    try host.w25RuntimeCommandSync(sessionID: sessionID, requirement: requirement)
                }
            )
        } catch {
            failSessionCreation(target.creationHandle, message: "This lane changed before its initial configuration completed.")
            return incomplete
        }
        // Auto-join before the first save so the lane's placement is durable with it.
        // Provenance was installed by the fresh-session seam before this first dirty marking.
        guard await host.w25StampNewLaneAutoJoinAndMarkDirty(
            tabID: target.tabID,
            creatorSessionID: creatorSessionID,
            stampScopeID: spawnAdmission?.stampScopeID,
            stampLease: spawnAdmission?.stampLease
        ) else {
            failSessionCreation(target.creationHandle, message: "This lane changed before its initial configuration completed.")
            return incomplete
        }
        #if DEBUG
            await test_afterOversightLaneProvision?(target.tabID)
        #endif
        do {
            try await requireCurrentMCPWorkspaceTarget(settledTarget, expectedWorkspaceID: expectedWorkspaceID)
            try await mcpConfigureSession(
                tabID: target.tabID,
                agentRaw: selection.agentRaw,
                modelRaw: selection.modelRaw,
                reasoningEffortRaw: selection.reasoningEffortRaw,
                requireInactiveRunState: true,
                workspaceAuthority: .init(
                    target: settledTarget,
                    expectedWorkspaceID: expectedWorkspaceID,
                    allowMatchingControlledSession: false
                ),
                creationHandle: target.creationHandle
            )
            try await requireCurrentMCPWorkspaceTarget(settledTarget, expectedWorkspaceID: expectedWorkspaceID)
            try await mcpApplyModelParameterSelections(
                tabID: target.tabID,
                selections: selection.modelParameterSelections,
                creationHandle: target.creationHandle
            )
            guard await host.w25LaneSelectionMatches(tabID: target.tabID, selection: selection) else {
                failSessionCreation(target.creationHandle, message: "This lane's initial model selection could not be configured.")
                return incomplete
            }
            try Task.checkCancellation()
        } catch {
            failSessionCreation(target.creationHandle, message: "This lane did not finish its initial configuration. Create a new lane.")
            return incomplete
        }

        guard let creationHandle = target.creationHandle,
              await host.w25CreationHandleMatchesTab(
                  tabID: target.tabID,
                  sessionID: sessionID,
                  workspaceID: expectedWorkspaceID,
                  creationHandle: creationHandle
              ),
              await commitConfiguredSessionCreation(handle: creationHandle)
        else {
            // A configured write failure retains the same owner's ready-to-persist snapshot.
            // Only a still-preparing creation can be failed here; ordinary autosave stays blocked.
            failSessionCreation(target.creationHandle, message: "This lane did not finish its initial configuration. Create a new lane.")
            return incomplete
        }
        guard !Task.isCancelled else { return incomplete }
        guard let bindingToken = await host.w25FinalizeCreatedLaneToken(
            tabID: target.tabID,
            sessionID: sessionID,
            creatorSessionID: creatorSessionID
        ) else { return incomplete }
        return .created(sessionID: sessionID, tabID: target.tabID, bindingToken: bindingToken)
    }

    /// Exact-incarnation read for cap and retirement checks; a stale endpoint never inherits a
    /// replacement's provenance merely because the session UUID is the same.
    func agentSessionLinkLaneProvenance(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> UUID? {
        guard let snapshot = w25_tabSessionSnapshotsByTabID[endpoint.tabID],
              snapshot.activeAgentSessionID == endpoint.sessionID,
              agentSidebarOversightTargetEndpoint(tabID: endpoint.tabID, expectedSessionID: endpoint.sessionID) == endpoint
        else { return nil }
        return snapshot.hasLoadedPersistedState
            ? snapshot.createdByOverseerSessionID
            : ownerValidatedSessionIndex[endpoint.sessionID]?.createdByOverseerSessionID
    }

    func agentSessionLinkLaneCreatorLabel(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> String? {
        guard let creatorID = agentSessionLinkLaneProvenance(for: endpoint) else { return nil }
        return agentSessionLinkLocalCreatorLabel(creatorID: creatorID)
    }

    /// Known row identity: never search unrelated live sessions. A matching hydrated nil is
    /// authoritative; an unhydrated freshly provisioned creator still wins before index publication.
    func agentSessionLinkLaneCreatorSessionID(tabID: UUID, expectedSessionID: UUID) -> UUID? {
        if let live = sidebarLiveSessionSnapshot(for: tabID), live.activeAgentSessionID == expectedSessionID {
            return live.createdByOverseerSessionID
                ?? (live.hasLoadedPersistedState ? nil : ownerValidatedSessionIndex[expectedSessionID]?.createdByOverseerSessionID)
        }
        return ownerValidatedSessionIndex[expectedSessionID]?.createdByOverseerSessionID
    }

    func agentSidebarLaneCreator(
        tabID: UUID,
        expectedSessionID: UUID,
        names: [UUID: String]? = nil,
        archived: Bool = false
    ) -> (sessionID: UUID, label: String)? {
        if !archived, let live = sidebarLiveSessionSnapshot(for: tabID), live.activeAgentSessionID != expectedSessionID {
            return nil
        }
        guard let creatorID = agentSessionLinkLaneCreatorSessionID(tabID: tabID, expectedSessionID: expectedSessionID) else { return nil }
        let label = (names ?? sidebarCreatorDisplayNames)[creatorID]
            ?? agentSessionLinkLocalCreatorLabel(creatorID: creatorID)
        return (creatorID, label)
    }

    func agentSessionLinkLocalCreatorLabel(creatorID: UUID) -> String {
        let name = ownerValidatedSessionIndex[creatorID]?.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.flatMap { $0.isEmpty ? nil : $0 }
            ?? AgentMonitorSessionIDFormatter.short(creatorID)
    }

    /// Preflight or stash one exact inactive lane. The commit:false phase runs the same required
    /// flush, cascade, and post-preflight CAS checks as the stash, plus a non-mutating save-admission
    /// probe — it only skips the projection mutation. The flush is deliberately effectful: real
    /// save I/O is what freshens the stale child headers the post-preflight rescan relies on.
    /// Commit re-runs every check with fresh claims.
    func agentSessionLinkRetireLane(
        endpoint: DomainAgentSessionLinkEndpointIdentity,
        commit: Bool,
        isStillRetirable: @escaping @MainActor () -> Bool,
        descendantSessionIDs: Set<UUID> = [],
        didStash: @MainActor (Set<UUID>) -> Void = { _ in }
    ) async -> Bool {
        let canRetire: @MainActor () -> Bool = { [weak self] in
            guard let self,
                  isStillRetirable(),
                  agentSessionLinkLaneIsQuiescentAndRetirable(endpoint: endpoint)
            else { return false }
            return true
        }
        guard canRetire(),
              await runtimeHost.w25LaneIsQuiescentAndRetirableSync(
                  endpoint: endpoint,
                  indexEntries: ownerValidatedSessionIndex
              ),
              let promptManager, let workspaceManager else { return false }
        let subtreeTabIDs = Set(promptManager.currentComposeTabs.compactMap { tab in
            tab.activeAgentSessionID.map { descendantSessionIDs.contains($0) } == true ? tab.id : nil
        }).union([endpoint.tabID])
        let report = await promptManager.stashComposeTabs(
            withIDs: subtreeTabIDs,
            isMutationContextCurrent: canRetire,
            postPreflightValidation: canRetire,
            expandCascade: true,
            validateOnly: !commit
        )
        guard report.rejections.isEmpty else { return false }
        guard commit else {
            return workspaceManager.canAdmitLifecycleWorkspaceSave(workspaceID: endpoint.workspaceID)
        }
        guard report.removedComposeTabIDs.contains(endpoint.tabID),
              workspaceManager.activeWorkspace?.stashedTabs.contains(where: {
                  $0.tab.id == endpoint.tabID
              }) == true
        else { return false }
        didStash(report.removedComposeTabIDs)
        // The stash has committed in memory, so the lane is retired even when this canonical save
        // is not admitted: the normal save cadence persists it later, and the accepted worst case
        // is the tab returning unlinked after a crash. The save still runs — the retirement
        // activation claim stays held by the bridge until it settles, so another window cannot
        // reload the pre-stash binding in the meantime — but its admission no longer gates the
        // outcome; only an uncommitted stash may report `unlinked_not_stashed`.
        _ = await workspaceManager.pollAndSaveStateWithOutcomeAsync(
            workspaceID: endpoint.workspaceID,
            source: WorkspaceSaveSource("oversightLaneRetirement")
        )
        return true
    }

    private func agentSessionLinkLaneIsQuiescentAndRetirable(
        endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        guard let snapshot = w25_liveTabSnapshot(for: endpoint.tabID),
              snapshot.activeAgentSessionID == endpoint.sessionID,
              agentSidebarOversightTargetEndpoint(tabID: endpoint.tabID, expectedSessionID: endpoint.sessionID) == endpoint,
              snapshot.isLaneQuiescent,
              !AgentSessionLaneChildRetirementRecord.hasBlockingDescendant(
                  of: endpoint.sessionID, in: agentSessionLinkChildRetirementRecords()
              )
        else { return false }
        return true
    }

    /// The synchronous slice of the retire CAS run immediately before unlinking: endpoint
    /// currentness, target quiescence, live subtree settlement, and the save-admission probe.
    func agentSessionLinkRetirementReadiness(endpoint: DomainAgentSessionLinkEndpointIdentity) -> Bool {
        guard agentSessionLinkLaneIsQuiescentAndRetirable(endpoint: endpoint),
              let workspaceManager
        else { return false }
        return workspaceManager.canAdmitLifecycleWorkspaceSave(workspaceID: endpoint.workspaceID)
    }
}

extension AgentSessionLinkRuntimeBridge {
    /// Agent-facing detail for an unclassified lane host error, or nil when the text is internal.
    static func laneHostAgentFacingDetail(_ error: any Error) -> String? {
        guard case let MCPError.invalidParams(detail)? = error as? MCPError,
              let detail, !detail.isEmpty else { return nil }
        return String(detail.prefix(400))
    }
}
