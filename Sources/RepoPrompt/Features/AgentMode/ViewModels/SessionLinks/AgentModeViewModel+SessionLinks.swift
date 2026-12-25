import Combine
import Foundation
import MCP
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptInstrumentation

// The window-local host surface for oversight: candidates, exact projections, and observation.
//
// This extension is where the view model exposes its live sessions to the oversight subsystem —
// endpoint candidates for `AgentSessionLinkEndpointResolver`, the exact per-endpoint monitor
// projection and its single post-storage invalidation seam
// (`agentSessionLinkMutateProjectionStorage`), durable Auto-wake selection writes, `waiting_on`
// publication, and the status observation the runtime bridge subscribes to. It coordinates with
// `AgentSessionLinkRuntimeBridge` (process-wide owner of links and observations) and
// `AgentModeViewModel+SessionLinkAutoWake` (which it fences on every selection change).
// Invariants: the projection map is mutated in exactly one place and posts exactly one notification
// per logical batch, and a presentation-only repaint can never publish prompt inventory, reconcile
// the passive queue, or become an Auto-wake.

// MARK: - Location projection

/// One live incarnation and the execution-location label its observers currently render.
///
/// UI only, exactly like the label on the candidate it mirrors: it never enters an agent-facing
/// snapshot, inventory, prompt, or MCP payload.
struct AgentSessionLinkLocationProjection: Equatable {
    let endpoint: DomainAgentSessionLinkEndpointIdentity
    let label: String
}

typealias W25TeardownMCPControlHandler = @MainActor (AgentTabSession, Bool) async -> Void
typealias W25CreationCheck = @MainActor (AgentSessionCreationHandle) -> Bool
typealias W25CreationRequirement = @MainActor (AgentSessionCreationHandle) throws -> Void
typealias W25CommandAdmitter = @MainActor (UUID, AgentSessionRuntimeStore.CommandRequirement) throws -> AgentSessionRuntimeStore.Command?

// MARK: - Candidates, snapshots, and observation

extension AgentModeViewModel {
    /// Live oversight candidates owned by this window, taken without focusing, activating, or
    /// switching anything.
    ///
    /// - Parameter isWindowClosing: the owning window's `isClosing` flag. A closing window's tabs are
    ///   never offered as endpoints.
    func agentSessionLinkCandidates(isWindowClosing: Bool, includeLocation: Bool = true) -> [AgentSessionLinkEndpointCandidate] {
        guard let workspaceManager else { return [] }
        return workspaceManager.workspaces.filter { $0.id == workspaceManager.activeWorkspaceID }.flatMap { workspace in
            workspace.composeTabs.compactMap { tab in
                guard let sessionID = tab.activeAgentSessionID else { return nil }
                return agentSessionLinkCandidate(
                    tabID: tab.id, sessionID: sessionID, tabName: tab.name,
                    isWindowClosing: isWindowClosing, includeLocation: includeLocation
                )
            }
        }
    }

    /// Fresh exact addressing shares the indexed model route, but keeps real presentation fields.
    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        guard endpoint.windowID == windowID,
              let candidate = agentSessionLinkCandidate(
                  workspaceID: endpoint.workspaceID, tabID: endpoint.tabID,
                  sessionID: endpoint.sessionID, isWindowClosing: false,
                  includeLocation: includeLocation
              ), candidate.domainEndpoint == endpoint else { return nil }
        return candidate
    }

    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>, includeLocation: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
        var result = Dictionary(uniqueKeysWithValues: sessionIDs.map { ($0, [AgentSessionLinkEndpointCandidate]()) })
        guard let workspaceManager, let workspaceID = workspaceManager.activeWorkspaceID else { return result }
        for sessionID in sessionIDs {
            result[sessionID] = workspaceManager.agentSessionLifecycleTabs(workspaceID: workspaceID, sessionID: sessionID)
                .compactMap { tab in
                    agentSessionLinkCandidate(
                        tabID: tab.id, sessionID: sessionID,
                        tabName: tab.name, isWindowClosing: false, includeLocation: includeLocation
                    )
                }
        }
        return result
    }

    /// Batch callers already read the name from the current model in this synchronous MainActor
    /// pass. Reuse that value while retaining the existing indexed identity/incarnation validation.
    private func agentSessionLinkCandidate(
        workspaceID: UUID, tabID: UUID, sessionID: UUID,
        tabName: String? = nil,
        isWindowClosing: Bool, includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        guard let identity = agentSessionLinkModelIdentity(
            workspaceID: workspaceID, tabID: tabID, sessionID: sessionID
        ), let name = tabName ?? workspaceManager?.modelRoutingTab(workspaceID: workspaceID, tabID: tabID)?.name
        else { return nil }
        return runtimeHost.w25SessionLinkCandidateForTabSync(
            tabID: tabID,
            windowID: windowID,
            identity: identity,
            tabName: name,
            isWindowClosing: isWindowClosing,
            includeLocation: includeLocation,
            fallbackWorktreeLabel: { [self] in primaryExecutionWorktreeIndicator(forTabID: $0)?.label },
            fallbackWorkspaceName: { [self] in workspaceManager?.workspace(withID: $0)?.name }
        )
    }

    // MARK: - Discovery epochs and lazy binding descriptors

    /// Stages: queued (0), entered (1), installed (2), and asynchronous cleanup finished (3).
    func logAgentSessionDiscoveryAdoption(owner: SessionIndexOwner, workspace: WorkspaceModel?, stage: Int) {
        restorePerfRecorder.startupPhase(.oversightDiscoveryAdoption, debug: true, window: windowID, fields: [
            "stage": stage,
            "activation": Int(clamping: owner.activationEpoch),
            "epoch": Int(clamping: agentSessionLinkDiscoveryGeneration),
            "latest_owner_matches": sessionIndexStore.latestSessionIndexOwner == owner ? 1 : 0,
            "installed_owner_matches": sessionIndexOwner == owner ? 1 : 0,
            "activation_current": sessionIndexStore.isWorkspaceActivationCurrent(owner, workspace: workspace) ? 1 : 0,
            "owner_current": sessionIndexStore.isOwnerCurrent(owner) ? 1 : 0
        ])
    }

    /// Starts a new discovery level for one workspace activation.
    ///
    /// Called at the start of every activation this window still owns. A superseded activation that
    /// began a level and then exited early simply leaves that level behind: its successor began a
    /// newer one, and only the newest level is ever read.
    @discardableResult
    func beginAgentSessionLinkDiscoveryEpoch(workspaceID: UUID?) -> AgentSessionLinkDiscoveryEpoch {
        agentSessionLinkDiscoveryGeneration &+= 1
        agentSessionLinkDiscoveryWorkspaceID = workspaceID
        restorePerfRecorder.startupPhase(.oversightDiscoveryCompletion, debug: true, window: windowID, fields: [
            "epoch": Int(clamping: agentSessionLinkDiscoveryGeneration), "completed": 0
        ])
        // Discovery state is pane presentation input (§4.2); it grants no session-link authority.
        syncTranscriptUIState()
        return AgentSessionLinkDiscoveryEpoch(
            windowID: windowID,
            workspaceID: workspaceID,
            generation: agentSessionLinkDiscoveryGeneration
        )
    }

    /// Marks one level complete, and only if it is still the current one.
    ///
    /// This is the stale-owner fence: an activation that was superseded while suspended resumes,
    /// reaches its exit, and finds its captured level is no longer current, so its completion is
    /// dropped instead of declaring a successor's bindings settled.
    func completeAgentSessionLinkDiscoveryEpoch(_ epoch: AgentSessionLinkDiscoveryEpoch) {
        guard epoch.windowID == windowID,
              epoch.generation == agentSessionLinkDiscoveryGeneration,
              epoch.workspaceID == agentSessionLinkDiscoveryWorkspaceID
        else {
            #if DEBUG
                // A stale workspace owner completing a level it no longer owns is the exact race the
                // fence exists for, so it is worth one line even though nothing changed.
                restorePerfRecorder.event(
                    "oversight.discovery",
                    fields: [
                        "state": "stale_owner_ignored",
                        "windowID": String(epoch.windowID),
                        "epoch": String(epoch.generation),
                        "current": String(agentSessionLinkDiscoveryGeneration)
                    ]
                )
            #endif
            return
        }
        let didComplete = agentSessionLinkDiscoveryCompletedGeneration != epoch.generation
        agentSessionLinkDiscoveryCompletedGeneration = epoch.generation
        if didComplete {
            restorePerfRecorder.startupPhase(
                .oversightDiscoveryCompletion, debug: true,
                window: epoch.windowID,
                fields: ["epoch": Int(clamping: epoch.generation), "completed": 1]
            )
        }
        syncTranscriptUIState()
        #if DEBUG
            restorePerfRecorder.event(
                "oversight.discovery",
                fields: [
                    "state": "current_owner_complete",
                    "windowID": String(epoch.windowID),
                    "epoch": String(epoch.generation)
                ]
            )
        #endif
        // Settling the current level is one of the barriers automatic restoration waits on, so it has
        // to wake reconciliation. The event carries nothing; the coordinator rereads every level.
        AgentSessionRuntimeHost.w25SignalCandidateReadinessChangedSync()
    }

    var agentSessionLinkDiscoveryState: AgentSessionLinkDiscoveryState {
        AgentSessionLinkDiscoveryState(
            epoch: AgentSessionLinkDiscoveryEpoch(
                windowID: windowID,
                workspaceID: agentSessionLinkDiscoveryWorkspaceID,
                generation: agentSessionLinkDiscoveryGeneration
            ),
            isComplete: agentSessionLinkDiscoveryCompletedGeneration == agentSessionLinkDiscoveryGeneration
        )
    }

    /// Identity-only descriptors for every compose-tab binding in this window's active workspace.
    ///
    /// Deliberately built from the workspace model rather than from `sessions`: a background tab that
    /// has never been visited has no live `TabSession` and would be invisible to the candidate sweep,
    /// which is exactly the case restoration must be able to *wait* on instead of concluding the
    /// session is gone. Reading the model hydrates nothing.
    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        guard let workspaceManager,
              let activeWorkspaceID = workspaceManager.activeWorkspaceID,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == activeWorkspaceID })
        else {
            return []
        }
        return workspace.composeTabs.compactMap { tab in
            guard let sessionID = tab.activeAgentSessionID else { return nil }
            return AgentSessionLinkComposeTabDescriptor(
                windowID: windowID,
                workspaceID: workspace.id,
                tabID: tab.id,
                sessionID: sessionID
            )
        }
    }

    /// Loads, in the background, the persisted state of this window's compose tabs bound to one of
    /// `sessionIDs`, so saved oversight pairs can be restored at launch.
    ///
    /// Passive by construction: `ensureSessionReady` with its default arguments only reads the
    /// session payload from disk. It does not select the tab, focus the window, or start or reconnect
    /// a provider. Tabs already hydrated or already loading are skipped (the load joins in-flight
    /// work anyway).
    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>) {
        let discovery = agentSessionLinkDiscoveryState
        guard discovery.isComplete else { return }
        for descriptor in agentSessionLinkComposeTabDescriptors()
            where sessionIDs.contains(descriptor.sessionID)
            && discovery.epoch.workspaceID == descriptor.workspaceID
        {
            let tabID = descriptor.tabID
            if sidebarLiveSessionSnapshot(for: tabID)?.hasLoadedPersistedState == true {
                continue
            }
            let host = runtimeHost
            Task { [weak self] in
                guard let self, await host.w25NeedsPersistedHydration(tabID: tabID) else { return }
                #if DEBUG
                    await test_beforeRestorationHydrationAdmission?()
                    defer { test_restorationHydrationTaskDidFinish?() }
                #endif
                guard agentSessionLinkDiscoveryState == discovery,
                      agentSessionLinkComposeTabDescriptors().contains(descriptor)
                else { return }
                _ = await ensureSessionReady(tabID: tabID)
            }
        }
    }

    func agentSessionLinkCandidate(
        tabID: UUID,
        sessionID: UUID,
        tabName: String,
        isWindowClosing: Bool,
        includeLocation: Bool = true
    ) -> AgentSessionLinkEndpointCandidate? {
        guard let identity = agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID),
              identity.sessionID == sessionID
        else {
            return nil
        }
        return runtimeHost.w25SessionLinkCandidateForTabSync(
            tabID: tabID,
            windowID: windowID,
            identity: identity,
            tabName: tabName,
            isWindowClosing: isWindowClosing,
            includeLocation: includeLocation,
            fallbackWorktreeLabel: { [self] in primaryExecutionWorktreeIndicator(forTabID: $0)?.label },
            fallbackWorkspaceName: { [self] in workspaceManager?.workspace(withID: $0)?.name }
        )
    }

    func agentSessionLinkCandidate(
        session: TabSession,
        identity: AgentSessionLifecycleAuthority.Identity,
        tabName: String,
        providerDisplayName: String,
        isWindowClosing: Bool,
        includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        runtimeHost.w25SessionLinkCandidateSync(
            session: session,
            windowID: windowID,
            identity: identity,
            tabName: tabName,
            providerDisplayName: providerDisplayName,
            isWindowClosing: isWindowClosing,
            includeLocation: includeLocation,
            fallbackWorktreeLabel: { [self] in primaryExecutionWorktreeIndicator(forTabID: $0)?.label },
            fallbackWorkspaceName: { [self] in workspaceManager?.workspace(withID: $0)?.name }
        )
    }

    /// One live incarnation's effective, UI-only execution-location label.
    ///
    /// Built from exactly the inputs the candidate carries, so a comparison across a mutation
    /// answers "would any Oversee row render differently?" rather than "did some worktree field
    /// change?". A color, icon, or head-only edit therefore compares equal and repaints nothing.
    func agentSessionLinkLocationProjection(forTabID tabID: UUID) -> AgentSessionLinkLocationProjection? {
        runtimeHost.w25LocationProjectionSync(
            forTabID: tabID,
            fallbackWorktreeLabel: { [self] in primaryExecutionWorktreeIndicator(forTabID: $0)?.label },
            fallbackWorkspaceName: { [self] in workspaceManager?.workspace(withID: $0)?.name }
        )
    }

    /// Repaints the observers of one tab when its effective location label actually changed.
    ///
    /// Presentation only: it fires the projection-only sink and nothing else. A changed *endpoint*
    /// is deliberately not treated as a location delta — an in-place rebind is a lifecycle event the
    /// authoritative paths already own, and repainting a superseded incarnation's observers here
    /// would only race them.
    func notifyAgentSessionLinkLocationChange(
        forTabID tabID: UUID,
        from previous: AgentSessionLinkLocationProjection?
    ) {
        guard let previous,
              let current = agentSessionLinkLocationProjection(forTabID: tabID),
              current.endpoint == previous.endpoint,
              current.label != previous.label
        else {
            return
        }
        AgentSessionRuntimeHost.w25NotifyLocationChangedSync(endpoint: current.endpoint)
    }

    /// Sanitized status projection for one live endpoint.
    ///
    /// This carries status only. Interaction identifiers, prompt/option bodies, tool payloads, run
    /// identifiers, paths, and worktree metadata never enter it; the domain snapshot additionally
    /// normalizes and byte-caps every textual field it accepts.
    func agentSessionLinkObservationSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot {
        let counts = agentSessionLinkCensusWorkspaceID == candidate.workspaceID
            ? agentSessionLinkSubagentCensus.counts(for: candidate.sessionID)
            : nil
        return runtimeHost.w25ObservationSnapshotSync(
            for: candidate,
            subagentCounts: counts.map { (running: $0.running, finished: $0.finished) },
            children: counts == nil ? [] : agentSessionLinkSubagentCensus.childrenByParent[candidate.sessionID] ?? []
        )
    }

    /// Refresh durable child metadata once for a poll/wait batch. The synchronous snapshot path
    /// reads only the already-merged parent lookup and never scans the registry per target.
    ///
    /// Runs on every `poll`/`wait`, so it reads only the cached metadata index (one index-file read on
    /// a cold cache) and never backfills or reconciles session files on this hot path.
    func agentSessionLinkRefreshSubagentCensus(for workspace: WorkspaceModel) async {
        agentSessionLinkSubagentRefreshGeneration &+= 1
        let generation = agentSessionLinkSubagentRefreshGeneration
        let persisted = await agentSessionLinkPersistedSubagentMetaLoader(workspace)
        guard !Task.isCancelled,
              generation == agentSessionLinkSubagentRefreshGeneration,
              workspaceManager?.activeWorkspace?.id == workspace.id
        else { return }
        // An unavailable index keeps the last good list instead of flapping `finished` counts (and
        // the change cursor) on a transient read failure. A list from another workspace is already
        // excluded by the rebuild's workspace gate, and committed deletions are filtered on rebuild.
        guard let persisted else { return }
        agentSessionLinkPersistedSubagentWorkspaceID = workspace.id
        agentSessionLinkPersistedSubagentMeta = persisted
        rebuildAgentSessionLinkSubagentCensus()
    }

    /// A durable tombstone is definitive even before all windows finish closing their tabs or
    /// metadata/index cleanup. Forget it process-wide so parked parent observers see removal.
    func agentSessionLinkForgetDeletedSubagent(_ sessionID: UUID) {
        agentSessionLinkPersistedSubagentMeta.removeAll { $0.id == sessionID }
        rebuildAgentSessionLinkSubagentCensus()
    }

    func rebuildAgentSessionLinkSubagentCensus(reconcileLiveObservers: Bool = false) {
        // Independent production hosts share the workspace partition installed by WindowStatesManager.
        guard !runtimeHost.w25IsCanonicalIndependentHostSync() else { return }
        guard let workspaceManager, let workspace = workspaceManager.activeWorkspace, !workspace.composeTabsDecodeWasLossy else {
            agentSessionLinkCensusWorkspaceID = nil
            agentSessionLinkChildRunSubscriptions.removeAll()
            return
        }
        let activeWorkspaceID = workspace.id
        let tabs = AgentSessionLinkSubagentCensus.TabMembership(
            workspace.composeTabs.map {
                .init(tabID: $0.id, location: .composed, activeAgentSessionID: $0.activeAgentSessionID, isPinned: $0.isPinned)
            } + workspace.stashedTabs.map {
                .init(tabID: $0.tab.id, location: .stashed, activeAgentSessionID: $0.tab.activeAgentSessionID, isPinned: $0.tab.isPinned)
            }
        )
        guard let rebuilt = runtimeHost.w25RebuildSubagentCensusSync(
            activeWorkspaceID: activeWorkspaceID,
            persistedMeta: agentSessionLinkPersistedSubagentWorkspaceID == activeWorkspaceID ? agentSessionLinkPersistedSubagentMeta : [],
            ownerValidatedSessionIndex: ownerValidatedSessionIndex,
            tabs: tabs,
            reconcileLiveObservers: reconcileLiveObservers,
            hasNoCarriersForTab: { tabID in
                workspaceManager.sessionCarriers(sessionIDs: [], tabIDs: [tabID]).isEmpty
            },
            onRunStateChanged: { [weak self] in
                Task { [weak self] in
                    await self?.rebuildAgentSessionLinkSubagentCensus()
                }
            }
        ) else { return }
        if let subscriptions = rebuilt.subscriptions {
            agentSessionLinkChildRunSubscriptions = subscriptions
        }
        let updated = rebuilt.updated
        let changedParents = updated.changedParents(comparedTo: agentSessionLinkSubagentCensus)
        agentSessionLinkSubagentCensus = updated
        agentSessionLinkCensusWorkspaceID = activeWorkspaceID
        if !changedParents.isEmpty {
            agentSessionLinkSubagentCensusChanged.send(changedParents)
        }
    }

    /// Status/activity-only projection: run state, pending interaction, and canonical activity.
    ///
    /// This is the UI path. It deliberately does not touch `items`, the canonical row count, or the
    /// assistant preview, so rendering an Oversee row never scans a transcript or runs the redaction
    /// regexes.
    /// The exact observer session's persisted **Auto-wake on updates** setting.
    func agentSessionLinkAutoWakeOnUpdatesEnabled(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Bool {
        runtimeHost.w25AutoWakeOnUpdatesEnabledSync(tabID: candidate.tabID, sessionID: candidate.sessionID)
    }

    func agentSessionLinkAutoWakeTargetSessionIDs(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> Set<UUID> {
        runtimeHost.w25AutoWakeTargetSessionIDsSync(tabID: candidate.tabID, sessionID: candidate.sessionID)
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeOnUpdatesEnabled(
        _ enabled: Bool,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        runtimeHost.w25SetWakePolicySync(.automaticUpdates(enabled), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetAutoWakeTargetSessionIDs(
        _ targetSessionIDs: Set<UUID>,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        runtimeHost.w25SetWakePolicySync(.selectedTargets(targetSessionIDs), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetRoutineWakeInterval(
        enabled: Bool,
        seconds: Int,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        runtimeHost.w25SetWakePolicySync(.routineInterval(enabled: enabled, seconds: seconds), for: endpoint)
    }

    @discardableResult
    func agentSessionLinkSetPeriodicIdleWake(
        _ change: AgentSessionLinkExecutionRuntime.PeriodicIdleWakeChange,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        runtimeHost.w25SetWakePolicySync(.periodicIdle(change), for: endpoint)
    }

    func agentSessionLinkWakePolicyDidChange(_ session: AgentTabSession) {
        guard let policy = runtimeHost.w25OversightPolicySnapshotSync(for: session) else { return }
        if var entry = ownerValidatedSessionIndex[policy.sessionID] {
            entry.autoWakeOnOversightUpdates = policy.autoWakeOnUpdates
            entry.agentSessionLinkAutoWakeTargetSessionIDs = policy.autoWakeTargetSessionIDs
            entry.routineWakeIntervalEnabled = policy.routineWakeIntervalEnabled
            entry.routineWakeIntervalSeconds = policy.routineWakeIntervalSeconds
            entry.periodicIdleWakeEnabled = policy.periodicIdleWakeEnabled
            entry.periodicIdleWakeIntervalSeconds = policy.periodicIdleWakeIntervalSeconds
            sessionIndexStore.applyLocalUpsert(entry)
        }
        syncStatusPillsUIStateIfMonitorStale()
    }

    @discardableResult
    func agentSessionLinkSetWaitingOn(
        _ waitingOn: DomainAgentSessionWaitingOn?,
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> Bool {
        runtimeHost.w25SetWaitingOnSync(waitingOn, for: endpoint)
    }

    func agentSessionLinkStatusProjection(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkStatusProjection? {
        runtimeHost.w25StatusProjectionSync(for: candidate)
    }

    /// Single source of truth for observed status.
    ///
    /// Both the narrow UI projection and the full agent-facing snapshot derive from this, so the two
    /// surfaces cannot report different states for the same session.
    static func statusProjection(for session: TabSession) -> AgentSessionLinkStatusProjection {
        AgentSessionRuntimeHost.w25StatusProjection(for: session)
    }

    /// Full agent-facing snapshot, including the redacted assistant preview.
    ///
    /// Reserved for target publication and `poll`; UI rendering must use `statusProjection` instead.
    static func observationSnapshot(
        for session: TabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionObservationSnapshot {
        AgentSessionRuntimeHost.w25ObservationSnapshot(
            for: session,
            candidate: candidate,
            subagentCounts: subagentCounts,
            children: children
        )
    }

    /// Passive board state from the target's own run, before `linkStatus` flattens terminal runs.
    /// Subagent counts are supplied by the caller so this projection remains independent of the
    /// view model's session collection; the caller reads them from `agentSessionLinkSubagentCensus`.
    static func laneBoard(
        for session: TabSession,
        blockers: [SendBlocker],
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionLaneBoard {
        AgentSessionRuntimeHost.w25LaneBoard(
            for: session,
            blockers: blockers,
            subagentCounts: subagentCounts,
            children: children
        )
    }

    nonisolated static func laneFailureReason(
        for runState: AgentSessionRunState,
        stamped: DomainAgentRunSnapshot.FailureReason?
    ) -> DomainAgentSessionLaneBoard.FailureReason? {
        switch runState {
        case .cancelled:
            .cancelled
        case .failed:
            stamped.flatMap { DomainAgentSessionLaneBoard.FailureReason(rawValue: $0.rawValue) }
        case .idle, .running, .waitingForUser, .waitingForQuestion, .waitingForApproval, .completed:
            nil
        }
    }

    /// The context load the target's context ring already shows, as recorded by its provider's usage
    /// estimator: Claude-family stream usage, Codex native token usage, or ACP `usage_update`
    /// occupancy.
    static func observationContextLoad(for session: TabSession) -> DomainAgentSessionContextLoad? {
        AgentSessionRuntimeHost.w25ObservationContextLoad(for: session)
    }

    /// Installs the tab-scoped observation for one overseen target.
    func agentSessionLinkInstallObservation(
        for candidate: AgentSessionLinkEndpointCandidate,
        onChange: @escaping AgentTabSession.VoidCallback
    ) -> AgentSessionLinkObservationToken? {
        runtimeHost.w25InstallLinkObservationSync(
            for: candidate,
            subagentCensusChanged: agentSessionLinkSubagentCensusChanged,
            onChange: onChange
        )
    }

    /// Stores an Oversee projection for one **exact incarnation** and republishes the status-pill
    /// snapshot when it belongs to the tab currently on screen.
    func agentSessionLinkPublishProjection(
        _ props: AgentMonitorPillProps,
        to endpoint: DomainAgentSessionLinkEndpointIdentity
    ) {
        if runtimeHost.w25StoreMonitorProjectionSync(props, for: endpoint) {
            agentSessionLinkProjectionDidChange()
        }
    }

    /// Names also invalidate archived/unlinked consumers whose exact projection props are equal.
    func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
        guard names != sidebarCreatorDisplayNames else { return }
        agentSessionLinkMutateProjectionStorage(creatorNames: names) { _ in }
    }

    /// Applies one logical exact-projection storage transaction and publishes one presentation
    /// invalidation only after every write and removal is visible.
    ///
    /// Synchronize both presentation consumers after the host committed its projection.
    /// The status-pill snapshot is ready before the sidebar observes the notification.
    ///
    /// The snapshot's only storage-derived field is `monitor`. The full snapshot (workflow,
    /// execution location, ...) is rebuilt only when the published `monitor` differs
    /// from its live derivation or belongs to another tab — which covers a change to the current
    /// tab's entry, a rebind whose new incarnation has no entry yet, and any current-tab presentation
    /// change still waiting on its own coalesced UI refresh. Otherwise the published snapshot is
    /// already the completed state, and the rebuild is skipped for every other endpoint's refresh.
    /// The notification is posted for every changed transaction exactly as before.
    private func agentSessionLinkMutateProjectionStorage(
        creatorNames: [UUID: String]? = nil,
        _ mutation: (inout [DomainAgentSessionLinkEndpointIdentity: AgentMonitorPillProps]) -> Void
    ) {
        var updated = monitorPillPropsByEndpoint
        mutation(&updated)
        let propsChanged = updated != monitorPillPropsByEndpoint
        guard propsChanged || creatorNames.map({ $0 != sidebarCreatorDisplayNames }) == true else { return }
        if let creatorNames {
            sidebarCreatorDisplayNames = creatorNames
        }
        monitorPillPropsByEndpoint = updated
        agentSessionLinkProjectionDidChange(reconcileRoles: propsChanged)
    }

    func agentSessionLinkProjectionDidChange(reconcileRoles: Bool = true) {
        if reconcileRoles { agentSessionLinkReconcileOversightColourSlots() }
        syncStatusPillsUIStateIfMonitorStale()
        NotificationCenter.default.post(
            name: .agentSessionLinkOverseerProjectionDidChange,
            object: self
        )
    }

    func pauseAgentSessionLinksForWorkspaceSwitch(routeID: Int, workspaceID: UUID) async {
        #if DEBUG
            if let bridge = test_workspaceSwitchOversightBridge {
                await bridge.pauseOversightForWorkspaceSwitch(
                    presentationWindowID: windowID,
                    routeID: routeID,
                    workspaceID: workspaceID
                )
                return
            }
        #endif
        await AgentSessionLinkRuntimeBridge.shared.pauseOversightForWorkspaceSwitch(
            presentationWindowID: windowID,
            routeID: routeID,
            workspaceID: workspaceID
        )
    }

    func monitorPillProps(for endpoint: DomainAgentSessionLinkEndpointIdentity) -> AgentMonitorPillProps? {
        runtimeHost.w25MonitorPropsSync(for: endpoint)
    }

    /// Whether the tab's exact current incarnation is presently overseeing at least one target.
    ///
    /// A session UUID match is insufficient: an in-place rebind advances the endpoint generations,
    /// and a projection addressed to the retired incarnation must fail closed.
    func agentSessionLinkIsOverseer(tabID: UUID, expectedSessionID: UUID) -> Bool {
        agentSessionLinkOversightRole(tabID: tabID, expectedSessionID: expectedSessionID).overseeingCount > 0
    }

    /// Presentation-only roles for the exact current incarnation. Neither a durable
    /// session UUID nor a cached map key alone proves that this projection is current.
    func agentSessionLinkOversightRole(tabID: UUID, expectedSessionID: UUID) -> (overseeingCount: Int, isOverseen: Bool) {
        runtimeHost.w25OversightRoleSync(
            tabID: tabID,
            expectedSessionID: expectedSessionID,
            endpoint: runtimeHost.w25ObserverEndpointSync(tabID: tabID)
        )
    }

    /// Bulk equivalent of the scalar accessor for the sidebar. Resolve the first exact
    /// owning workspace (as `agentSessionLifecycleIdentity` does) in one membership
    /// pass, rather than scanning every workspace's tabs once for each sidebar row.
    /// This is a transient read-only projection, not a second identity cache.
    func agentSessionLinkOversightRoles(for rows: [SidebarSession]) -> [UUID: (overseeingCount: Int, isOverseen: Bool)] {
        let expectedSessionIDs = Dictionary(rows.compactMap { row in
            row.sessionID.map { (row.tabID, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return agentSessionLinkOversightRoles(expectedSessionIDs: expectedSessionIDs)
    }

    func agentSessionLinkOversightRoles(expectedSessionIDs: [UUID: UUID]) -> [UUID: (overseeingCount: Int, isOverseen: Bool)] {
        guard !expectedSessionIDs.isEmpty else { return [:] }
        var resolvedTabIDs: Set<UUID> = []
        var matchingTabs: [(workspaceID: UUID, tabID: UUID, expectedSessionID: UUID)] = []
        for workspace in workspaceManager?.workspaces ?? [] {
            for tab in workspace.composeTabs {
                guard let expectedSessionID = expectedSessionIDs[tab.id],
                      tab.activeAgentSessionID == expectedSessionID,
                      resolvedTabIDs.insert(tab.id).inserted
                else { continue }
                matchingTabs.append((workspaceID: workspace.id, tabID: tab.id, expectedSessionID: expectedSessionID))
            }
        }
        return runtimeHost.w25OversightRolesSync(tabs: matchingTabs)
    }

    /// Convenience for callers that already hold a live tab identity.
    func agentSessionLinkIsOverseer(tabID: UUID) -> Bool {
        guard let sessionID = sidebarLiveSessionSnapshot(for: tabID)?.activeAgentSessionID else { return false }
        return agentSessionLinkIsOverseer(tabID: tabID, expectedSessionID: sessionID)
    }

    /// Reconciles the palette allocator with the overseers present in the published projections.
    /// Runs inside the sole storage-mutation boundary so every change notification already observes
    /// a settled slot map. A row's overseer appears either in its own inbound rows or, when only the
    /// overseer's row is projected here, through that row's outbound list.
    private func agentSessionLinkReconcileOversightColourSlots() {
        var firstLinkCreatedAt: [UUID: Date] = [:]
        func consider(_ overseerSessionID: UUID, createdAt: Date) {
            if let existing = firstLinkCreatedAt[overseerSessionID], existing <= createdAt {
                return
            }
            firstLinkCreatedAt[overseerSessionID] = createdAt
        }
        for props in monitorPillPropsByEndpoint.values {
            for row in props.inbound {
                consider(row.observerSessionID, createdAt: row.linkCreatedAt ?? .distantFuture)
            }
            if let sessionID = props.endpoint?.sessionID ?? props.sessionID {
                for row in props.outbound {
                    consider(sessionID, createdAt: row.linkCreatedAt ?? .distantFuture)
                }
            }
        }
        agentOversightColourAllocator.reconcile(activeOverseerFirstLinkDates: firstLinkCreatedAt)
    }

    /// The row's oversight roles for the Fb mark model: its own palette slot when it oversees,
    /// plus its overseers in link-creation order. Everything comes from the published projection
    /// and the in-memory allocator — no disk reads, no authority hop.
    func agentSidebarOversightRole(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> AgentSessionOversightRole {
        guard let endpoint = agentSidebarOversightTargetEndpoint(
            tabID: tabID,
            expectedSessionID: expectedSessionID
        ),
            let props = monitorPillProps(for: endpoint),
            props.endpoint == endpoint
        else {
            return .none
        }
        let allocator = agentOversightColourAllocator
        return AgentSessionOversightRole.make(
            inbound: props.inbound.map {
                .init(
                    observerSessionID: $0.observerSessionID,
                    displayName: $0.displayName,
                    linkID: $0.linkID,
                    linkCreatedAt: $0.linkCreatedAt
                )
            },
            outbound: props.outbound.map { .init(displayName: $0.displayName) },
            ownSessionID: props.sessionID ?? expectedSessionID,
            slot: { allocator.slot(for: $0) }
        )
    }

    /// Current target-centric oversight choices for one exact active sidebar row.
    ///
    /// The tab and session checks reject stale sidebar snapshots, while the two endpoint checks keep
    /// an in-place rebind from inheriting either the enclosing projection or its target menu.
    func agentSidebarOversightMenuProps(
        tabID: UUID,
        expectedSessionID: UUID?
    ) -> AgentSidebarOversightMenuProps? {
        guard let expectedSessionID,
              let endpoint = agentSidebarOversightTargetEndpoint(tabID: tabID, expectedSessionID: expectedSessionID),
              var menu = AgentSessionLinkRuntimeBridge.shared.presentation.sidebarOversightMenu(for: endpoint),
              menu.targetEndpoint == endpoint, menu.targetSessionID == expectedSessionID
        else { return nil }
        let creatorID = agentSessionLinkLaneCreatorSessionID(tabID: endpoint.tabID, expectedSessionID: endpoint.sessionID)
        menu.creatorSessionID = creatorID
        menu.createdByLabel = creatorID.map { sidebarCreatorDisplayNames[$0] ?? agentSessionLinkLocalCreatorLabel(creatorID: $0) }
        // Match the pill's persistence blocker without changing lifecycle eligibility.
        return menu.withObserverIneligibleReason(
            agentSessionLinkPersistencePresentation.addBlockerMessage ?? menu.observerIneligibleReason
        )
    }

    func agentSidebarOversightSummary(tabID: UUID, expectedSessionID: UUID?) -> AgentSidebarOversightSummary? {
        guard let expectedSessionID,
              let endpoint = agentSidebarOversightTargetEndpoint(tabID: tabID, expectedSessionID: expectedSessionID),
              var summary = AgentSessionLinkRuntimeBridge.shared.presentation.sidebarOversightSummary(for: endpoint)
        else { return nil }
        summary.observerIneligibleReason = agentSessionLinkPersistencePresentation.addBlockerMessage ?? summary.observerIneligibleReason
        return summary
    }

    /// Exact current endpoint behind one active sidebar row, independent of whether its target menu
    /// is presently projectable. System menus can outlive a rebind, so action feedback uses this
    /// identity to distinguish same-endpoint eligibility churn from a replacement incarnation.
    func agentSidebarOversightTargetEndpoint(
        tabID: UUID,
        expectedSessionID: UUID
    ) -> DomainAgentSessionLinkEndpointIdentity? {
        runtimeHost.w25ObserverEndpointIfMatchingSync(tabID: tabID, expectedSessionID: expectedSessionID)
    }

    /// Adds one exact current overseer to one exact target through the shared establishment core.
    func addAgentSidebarOversight(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSidebarOversightActionOutcome {
        await AgentSessionLinkRuntimeBridge.shared.addSidebarMonitorLink(
            observerEndpoint: observerEndpoint,
            targetEndpoint: targetEndpoint
        ).sidebarActionOutcome
    }

    /// Removes only the captured generation-qualified observer-target relationship.
    func stopAgentSidebarOversight(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity,
        expectedReference: DomainAgentSessionLinkReference
    ) async -> AgentSidebarOversightActionOutcome {
        switch await AgentSessionLinkRuntimeBridge.shared.stopMonitorLink(
            observerEndpoint: observerEndpoint,
            targetEndpoint: targetEndpoint,
            expectedReference: expectedReference
        ) {
        case .stopped:
            .changed
        case .alreadyStopped:
            .alreadyInRequestedState
        case .stoppedNotSaved:
            .failed(message: AgentSessionOversightPersistenceCopy.stopWriteFailed)
        case let .failed(message):
            .failed(message: message)
        }
    }

    /// Inverse-direction add for the sidebar's "Oversee" menu: the row
    /// rendered by the sidebar is the *observer*. Uses the general exact-endpoint Add so the row
    /// may acquire its first outbound link — the sidebar's existing-overseer precondition does
    /// not apply to this direction.
    func addAgentOversightLink(
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity,
        targetEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> AgentSidebarOversightActionOutcome {
        await AgentSessionLinkRuntimeBridge.shared.addMonitorLink(
            observerEndpoint: observerEndpoint,
            targetEndpoint: targetEndpoint
        ).sidebarActionOutcome
    }

    /// Pasted-ID resolution for the sidebar's outbound `Session ID…` sheet (choose a prospective
    /// target for this row-as-observer). Reuses the composer pill's resolver, except that an
    /// already-linked pair resolves to `.alreadyLinked` — the sheet closes silently rather than
    /// showing the "You're already overseeing this session." error.
    func resolveSidebarTargetCandidate(
        rawSessionID: String,
        observerEndpoint: DomainAgentSessionLinkEndpointIdentity
    ) async -> Result<AgentOversightSessionIDResolution, AgentOversightResolutionMessage> {
        let existingTargetIDs = Set(
            (monitorPillProps(for: observerEndpoint)?.outbound ?? [])
                .filter { $0.level == .manage }
                .map(\.targetSessionID)
        )
        switch await AgentSessionLinkRuntimeBridge.shared
            .resolveTargetCandidate(
                observerSessionID: observerEndpoint.sessionID,
                rawTargetSessionID: rawSessionID,
                existingOutboundTargetIDs: existingTargetIDs
            )
        {
        case let .success(candidate):
            return .success(.candidate(candidate))
        case .failure(.alreadyMonitoring):
            return .success(.alreadyLinked)
        case let .failure(failure):
            return .failure(AgentOversightResolutionMessage(message: failure.uiMessage))
        }
    }

    /// Eagerly revokes links for tabs whose live binding just disappeared, and drops their stale
    /// Oversee projections.
    func notifyAgentSessionLinkBindingsChanged(previous: [UUID: TabSession]) {
        let closedTabIDs = runtimeHost.w25ClosedBindingTabIDsSync(previous: previous)
        guard !closedTabIDs.isEmpty else { return }
        // sessions.removeValue/removeAll have already committed in this didSet. Retire the
        // presentation census before pruning can repaint rows or bindingEnded can suspend.
        AgentSessionLinkRuntimeBridge.shared.noteCandidateReadinessChanged()
        agentSessionLinkPruneProjections()
        runtimeHost.w25NotifyBindingEndedSync(tabIDs: closedTabIDs)
    }

    /// Every exact incarnation this window currently holds.
    ///
    /// Resolved through the lifecycle identity rather than assembled from `sessions` alone, so it is
    /// the same value space the bridge publishes against.
    func agentSessionLinkLiveEndpoints() -> Set<DomainAgentSessionLinkEndpointIdentity> {
        runtimeHost.w25LiveEndpointsSync()
    }

    /// Drops projections whose exact incarnation is no longer live in this window.
    ///
    /// Pruning by endpoint rather than by session UUID is what makes an in-place rebind drop the
    /// previous incarnation's rows: the UUID survives a rebind, so a UUID-scoped sweep would keep a
    /// projection the new incarnation was never granted.
    func agentSessionLinkPruneProjections() {
        let liveEndpoints = runtimeHost.w25PrunePromptStateAndReturnLiveEndpointsSync()
        let stale = monitorPillPropsByEndpoint.keys.filter { !liveEndpoints.contains($0) }
        agentSessionLinkMutateProjectionStorage { stored in
            for endpoint in stale {
                stored.removeValue(forKey: endpoint)
            }
        }
    }

    /// Live Add-eligibility inputs for one tab, read synchronously from current session state.
    func agentSessionLinkEligibilityInput(
        for session: TabSession,
        tabID: UUID
    ) -> AgentSessionLinkEndpointEligibility.Input {
        runtimeHost.w25EligibilityInputSync(
            for: session,
            tabID: tabID,
            identityProvider: { [self] tabID, sessionID in
                agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID)
            }
        )
    }

    /// Stores the process-wide durable-oversight level and repaints the pill.
    ///
    /// Broadcast to every window, including ones whose tabs hold no links: "saved oversight links
    /// can’t be changed" has to reach the tab that is about to try to create the first one.
    func agentSessionLinkApplyPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    ) {
        guard agentSessionLinkPersistencePresentation != presentation else { return }
        agentSessionLinkPersistencePresentation = presentation
        ui.statusPills.update(makeStatusPillsSnapshot())
    }

    /// Oversee props for the tab currently on screen, or an explicitly disabled projection when the
    /// tab has no durable top-level binding yet.
    func currentMonitorPillProps(tabID: UUID? = nil) -> AgentMonitorPillProps {
        guard let tabID = tabID ?? currentTabID else {
            return AgentMonitorPillProps.empty.withPersistence(
                agentSessionLinkPersistencePresentation,
                eligibilityReason: AgentMonitorPillProps.empty.canAddReason
            )
        }
        return runtimeHost.w25CurrentMonitorPillPropsSync(
            tabID: tabID,
            persistence: agentSessionLinkPersistencePresentation,
            identityProvider: { [self] tabID, sessionID in
                agentSessionLifecycleIdentity(tabID: tabID, expectedSessionID: sessionID)
            }
        )
    }

    /// Combines the authoritative link/notice projection with a **synchronously recomputed**
    /// `canAddReason`.
    ///
    /// Eligibility is not link state: hydration finishing or a binding settling changes whether Add
    /// is allowed, but neither produces an authority event. A link-less session whose projection was
    /// published while it was still loading (for example during a full refresh caused by some other
    /// session's link) would otherwise keep "Load this thread before adding sessions to oversee." forever. The
    /// stored props remain authoritative for outbound/inbound rows and notices.
    /// `currentEndpoint` addresses only the synthesized fallback; published props retain their endpoint.
    /// `nonisolated` because it is a pure function of its arguments: it touches no view-model state,
    /// which is what makes the stale-eligibility behaviour testable without building a view model.
    nonisolated static func monitorPillProps(
        sessionID: UUID,
        published: AgentMonitorPillProps?,
        currentEndpoint: DomainAgentSessionLinkEndpointIdentity? = nil,
        eligibility: AgentSessionLinkEndpointEligibility.Input,
        roleAllowsOutboundMonitoring: Bool,
        persistence: AgentSessionOversightPersistencePresentation = .noDurableLayer
    ) -> AgentMonitorPillProps {
        let eligibilityReason = AgentSessionLinkEndpointEligibility.addDisabledReason(
            eligibility,
            roleAllowsOutboundMonitoring: roleAllowsOutboundMonitoring
        )
        guard let published else {
            return AgentMonitorPillProps(
                sessionID: sessionID,
                endpoint: currentEndpoint,
                outbound: [],
                inbound: [],
                recentNotices: [],
                // Persistence wins over eligibility: a perfectly eligible session still cannot be
                // granted oversight while the durable record refuses to change.
                canAddReason: persistence.addBlockerMessage ?? eligibilityReason,
                persistence: persistence
            )
        }
        return published.withPersistence(persistence, eligibilityReason: eligibilityReason)
    }

    /// Generation-bearing capture for a Copy Session ID action offered on one row.
    func agentSessionCopyIDTarget(
        tabID: UUID,
        sessionID: UUID,
        tabName: String
    ) -> AgentSessionCopyIDTarget? {
        guard let candidate = agentSessionLinkCandidate(
            tabID: tabID,
            sessionID: sessionID,
            tabName: tabName,
            isWindowClosing: false
        ),
            AgentSessionCopyIDPolicy.isOfferable(candidate)
        else {
            return nil
        }
        return AgentSessionCopyIDTarget(candidate: candidate)
    }

    /// Revalidates a captured Copy Session ID target and, only if it is still the exact same live
    /// incarnation, writes its canonical UUID.
    ///
    /// - Returns: `true` when the clipboard was written. A `false` result means **zero** clipboard
    ///   writes happened, so the caller must not show success feedback.
    @discardableResult
    func copyAgentSessionID(
        target: AgentSessionCopyIDTarget,
        isWindowClosing: Bool = false,
        copyToClipboard: (String) -> Void = AgentSessionCopyIDClipboard.write
    ) -> Bool {
        guard !isWindowClosing else { return false }
        let live = agentSessionLinkCandidates(isWindowClosing: isWindowClosing)
        guard case let .copied(value) = AgentSessionCopyIDPolicy.outcome(
            for: target,
            liveCandidates: live
        ) else {
            return false
        }
        copyToClipboard(value)
        return true
    }

    // MARK: - Pure projections

    static func pendingInteractionKind(
        for session: TabSession
    ) -> DomainAgentSessionLinkPendingInteractionKind? {
        AgentSessionRuntimeHost.w25PendingInteractionKind(for: session)
    }

    static func linkStatus(
        for session: TabSession,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind?
    ) -> DomainAgentSessionLinkStatus {
        AgentSessionRuntimeHost.w25LinkStatus(for: session, pendingInteraction: pendingInteraction)
    }

    /// Conservative send-readiness for the published snapshot.
    ///
    /// The authoritative admission decision belongs to the send transaction; this value only tells an
    /// observer whether attempting a send is currently plausible, so it errs toward `false`.
    ///
    /// Every non-lifecycle blocker `AgentSessionLinkDeliveryReadiness.isTargetBusy` checks must appear
    /// here too. A blocker the readiness matrix enforces but this projection omits publishes
    /// `idle_for_send: true` for a target that `send` will still refuse, and `until: "sendable"` waits
    /// on exactly this field — so an omission turns the documented wait-then-send recipe back into
    /// the retry loop it exists to prevent.
    enum SendBlocker: String {
        case sessionUnavailable = "session_unavailable"
        case statusNotIdle = "status_not_idle"
        case runStateActive = "run_state_active"
        case persistedStateNotLoaded = "persisted_state_not_loaded"
        case bindingTransitionInProgress = "binding_transition_in_progress"
        case terminalCommitInProgress = "terminal_commit_in_progress"
        case mcpFollowUpRunPending = "mcp_follow_up_run_pending"
        case composerSubmissionInFlight = "composer_submission_in_flight"
        case preparingInitialWorktree = "preparing_initial_worktree"
        case changingExecutionLocation = "changing_execution_location"
        case pendingInstructions = "pending_instructions"
        case pendingACPSteeringInstructions = "pending_acp_steering_instructions"
        case pendingClaudeSteeringInstructions = "pending_claude_steering_instructions"
        case pendingAutoWake = "pending_auto_wake"
        case pendingSelfCompact = "pending_self_compact"
        case stopInProgress = "stop_in_progress"
        case backgroundCompactionSettling = "background_compaction_settling"
        case candidateClosing = "candidate_closing"
        case targetSubscriptionReadOnly = "target_subscription_read_only"
        case providerSwitchUnconfirmed = "provider_switch_unconfirmed"
        case providerHandoverNeedsReview = "provider_handover_needs_review"
    }

    /// One sample of every send-readiness condition. The board and `idleForSend` consume the same
    /// evaluator below; tests can exercise conditions that are otherwise private lifecycle state.
    struct SendReadinessInputs {
        var status: DomainAgentSessionLinkStatus
        var runStateIsActive: Bool
        var hasLoadedPersistedState: Bool
        var bindingTransitionInProgress: Bool
        var terminalCommitInProgress: Bool
        var mcpFollowUpRunPending: Bool
        var isComposerSubmissionInFlight: Bool
        var isPreparingInitialWorktree: Bool
        var isChangingExecutionLocation: Bool
        var hasPendingInstructions: Bool
        var hasPendingACPSteeringInstructions: Bool
        var hasPendingClaudeSteeringInstructions: Bool
        var hasPendingAutoWake: Bool
        var hasPendingSelfCompact: Bool
        var stopInProgress: Bool
        var backgroundCompactionSettling = false
        var isCandidateClosing: Bool
        var subscriptionAccountReadOnly = false
        var providerSwitchUnconfirmed = false
        var providerHandoverNeedsReview = false
    }

    static func sendReadinessInputs(
        session: TabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus
    ) -> SendReadinessInputs {
        AgentSessionRuntimeHost.w25SendReadinessInputs(
            session: session,
            candidate: candidate,
            status: status
        )
    }

    nonisolated static func sendBlockers(_ input: SendReadinessInputs) -> [SendBlocker] {
        var blockers: [SendBlocker] = []
        if input.status != .idle { blockers.append(.statusNotIdle) }
        if input.runStateIsActive { blockers.append(.runStateActive) }
        if !input.hasLoadedPersistedState { blockers.append(.persistedStateNotLoaded) }
        if input.bindingTransitionInProgress { blockers.append(.bindingTransitionInProgress) }
        if input.terminalCommitInProgress { blockers.append(.terminalCommitInProgress) }
        if input.mcpFollowUpRunPending { blockers.append(.mcpFollowUpRunPending) }
        if input.isComposerSubmissionInFlight { blockers.append(.composerSubmissionInFlight) }
        if input.isPreparingInitialWorktree { blockers.append(.preparingInitialWorktree) }
        if input.isChangingExecutionLocation { blockers.append(.changingExecutionLocation) }
        if input.hasPendingInstructions { blockers.append(.pendingInstructions) }
        if input.hasPendingACPSteeringInstructions { blockers.append(.pendingACPSteeringInstructions) }
        if input.hasPendingClaudeSteeringInstructions { blockers.append(.pendingClaudeSteeringInstructions) }
        if input.hasPendingAutoWake { blockers.append(.pendingAutoWake) }
        if input.hasPendingSelfCompact { blockers.append(.pendingSelfCompact) }
        if input.stopInProgress { blockers.append(.stopInProgress) }
        if input.backgroundCompactionSettling { blockers.append(.backgroundCompactionSettling) }
        if input.isCandidateClosing { blockers.append(.candidateClosing) }
        if input.subscriptionAccountReadOnly { blockers.append(.targetSubscriptionReadOnly) }
        if input.providerSwitchUnconfirmed { blockers.append(.providerSwitchUnconfirmed) }
        if input.providerHandoverNeedsReview { blockers.append(.providerHandoverNeedsReview) }
        return blockers.sorted { $0.rawValue < $1.rawValue }
    }

    static func latestVisibleAssistantPreview(for session: TabSession) -> String? {
        AgentSessionRuntimeHost.w25LatestVisibleAssistantPreview(for: session)
    }

    /// Redacted preview of the newest finished assistant message.
    ///
    /// Thinking, tool payloads, and streaming fragments are never previewed, and the surviving text
    /// is model-generated prose that can contain anything the target's provider echoed — pasted
    /// credentials, absolute paths, log excerpts. It therefore goes through the same oversight-scoped
    /// redactor the transcript sanitizer uses.
    ///
    /// Redaction happens **here**, before `DomainAgentSessionObservationSnapshot` applies its 280-byte
    /// cap. Capping first would let a secret straddling the boundary survive as a truncated fragment
    /// that the redactor never sees.
    ///
    private nonisolated static func redactedPeerPreview(_ text: String, homeDirectory: String) -> String? {
        let redacted = AgentSessionLinkTextRedactor
            .redact(text.trimmingCharacters(in: .whitespacesAndNewlines), homeDirectory: homeDirectory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return redacted.isEmpty ? nil : redacted
    }

    #if DEBUG
        nonisolated static func latestVisibleAssistantPreview(items: [AgentChatItem], homeDirectory: String) -> String? {
            items.last(where: AgentTabSession.isFinishedPeerAssistant).flatMap { redactedPeerPreview($0.text, homeDirectory: homeDirectory) }
        }
    #endif

    /// Never overlays a captured endpoint onto a replacement: recomputes only the live current
    /// owner, with its current generation, eligibility and activation.
    func agentSessionLinkRepaintCurrentPillIfOwned(_ session: AgentTabSession) {
        guard runtimeHost.w25CurrentSessionOwnsTabSync(session, currentTabID: currentTabID) else { return }
        syncStatusPillsUIStateIfMonitorStale()
    }

    func agentSessionLinkActivateOverseer(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, expected: AgentSessionOverseerBootstrapState
    ) -> Bool {
        guard runtimeHost.w25ActivateOverseerSync(for: endpoint, expected: expected) else { return false }
        syncStatusPillsUIStateIfMonitorStale()
        return true
    }
}
