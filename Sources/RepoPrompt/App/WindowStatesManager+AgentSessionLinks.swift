import AppKit
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptSettingsCore
import RepoPromptShared

// Cross-window `@MainActor` presentation and bridge-entry surface for oversight links.
//
// Runtime protocol conformances (`AgentSessionLinkEndpointHost`, `PreparedAgentSessionRuntimeRegistry`)
// and all runtime-store/session/execution-host access live on `AgentSessionLinksHostCoordinator` so
// `@MainActor` `WindowStatesManager` stays strictly isolated from `@AgentSessionActor` runtime types.
//
// This is the only `@MainActor` place that walks `allWindows` on oversight's behalf. It never
// switches, focuses, or activates a window: resolution, snapshotting, and observation remain
// read-only with respect to window state.
#if DEBUG
    enum AgentSessionLinkCatalogReadScope {
        static let isRoleLookupTaskLocal = BoxedTaskLocal<Bool>(false)
        static var isRoleLookup: Bool {
            isRoleLookupTaskLocal.get()
        }
    }

    /// Opt-in counters for the bounded actual-route catalog regression fixture.
    /// Lock-backed so both `@MainActor` tests and `@AgentSessionActor` runtime hosts can access it.
    enum AgentSessionLinkCatalogReadProbe {
        private struct State: Sendable {
            var enabled = false
            var snapshot = [0, 0, 0, 0]
            var roleSnapshot = [0, 0, 0, 0]
        }

        private static let state = OSAllocatedUnfairLock(initialState: State())

        static var enabled: Bool {
            get { state.withLock(\.enabled) }
            set { state.withLock { $0.enabled = newValue } }
        }

        static var snapshot: [Int] {
            get { state.withLock(\.snapshot) }
            set { state.withLock { $0.snapshot = newValue } }
        }

        static var roleSnapshot: [Int] {
            get { state.withLock(\.roleSnapshot) }
            set { state.withLock { $0.roleSnapshot = newValue } }
        }

        static func record(_ index: Int) {
            let isRoleLookup = AgentSessionLinkCatalogReadScope.isRoleLookup
            state.withLock { state in
                state.snapshot[index] += 1
                if isRoleLookup { state.roleSnapshot[index] += 1 }
            }
        }
    }
#endif

extension WindowStatesManager {
    static let agentHostRecoveryWarningPrefix = AgentSessionLinksHostCoordinator.agentHostRecoveryWarningPrefix
    typealias SavedOversightPreparationFailure = AgentSavedSessionTargetLoader.Failure

    /// W4-flippable runtime host coordinator paired 1-to-1 with this `WindowStatesManager`.
    var agentSessionLinksHost: AgentSessionLinksHostCoordinator {
        AgentSessionLinksHostCoordinator.coordinator(
            for: self,
            agentRuntimeStore: agentRuntimeStore,
            routingInventory: routingInventory,
            workspaceActivityCoordinator: workspaceActivityCoordinator,
            isSharedManager: self === WindowStatesManager.shared
        )
    }

    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)? {
        agentSessionLinksHost
    }

    // MARK: - Window snapshot push & MainActor projection helpers

    func buildAgentSessionLinksHostWindowSnapshot() -> AgentSessionLinksHostWindowSnapshot {
        var snapshot = AgentSessionLinksHostWindowSnapshot()
        snapshot.hasBeenPushed = true
        snapshot.restoreTopologyState = agentSessionOversightRestoreTopologyState
        guard !isTerminating else { return snapshot }
        let knownCreatorIDs = Set(
            agentRuntimeStore.directory.snapshot.entriesByKey.values.compactMap(\.createdByOverseerSessionID)
        )
        snapshot.discoveryStates = agentSessionLinkDiscoveryStatesSnapshotOnly()
        for window in allWindows {
            if let nsWindow = window.nsWindow {
                snapshot.sheetWindowsByWindowID[window.windowID] = .init(window: nsWindow)
            }
            guard !window.isClosing else { continue }
            if modelRoutingWindow(withID: window.windowID) === window {
                let settings = window.apiSettingsViewModel
                snapshot.modelAvailabilityByWindowID[window.windowID] = settings.agentAvailability
                snapshot.modelAvailabilityProvidersByWindowID[window.windowID] = { [weak settings] in
                    settings?.agentAvailabilitySnapshot ?? .none
                }
                if !knownCreatorIDs.isEmpty {
                    var labels: [UUID: String] = [:]
                    let index = window.agentModeViewModel.ownerValidatedSessionIndex
                    for creatorID in knownCreatorIDs {
                        if let name = index[creatorID]?.name.trimmingCharacters(in: .whitespacesAndNewlines),
                           !name.isEmpty
                        {
                            labels[creatorID] = name
                        }
                    }
                    if !labels.isEmpty {
                        snapshot.localCreatorLabelsByWindowID[window.windowID] = labels
                    }
                }
            }
            #if DEBUG
                let admittable = Set(window.workspaceManager.workspaces.compactMap { workspace -> UUID? in
                    window.workspaceManager.canAdmitLifecycleWorkspaceSave(workspaceID: workspace.id) ? workspace.id : nil
                })
                snapshot.debugWindowRuntimesByWindowID[window.windowID] = .init(
                    runtimeHost: window.agentModeViewModel.runtimeHost,
                    admittableLifecycleSaveWorkspaceIDs: admittable
                )
            #endif
        }
        return snapshot
    }

    func syncAgentSessionLinksHostTopologySnapshot() {
        agentSessionLinksHost.updateWindowSnapshot(buildAgentSessionLinksHostWindowSnapshot())
    }

    /// Update agreeing presentation metadata from a plain value pushed by `AgentSessionLinksHostCoordinator`.
    func applyDelegationPlacementProjection(_ projection: AgentSessionDelegationPlacementProjection) {
        for window in allWindows where window.workspaceManager.activeWorkspaceID == projection.workspaceID {
            let vm = window.agentModeViewModel
            if var entry = vm.ownerValidatedSessionIndex[projection.sessionID], entry.tabID == projection.tabID {
                entry.organizationalParentID = projection.organizationalParentID
                entry.delegationScopeID = projection.delegationScopeID
                vm.sessionIndexStore.applyLocalUpsert(entry)
            }
        }
    }

    func refreshLocalWindowSubagentCensus(targets: [(windowID: Int, workspaceID: UUID)]) async {
        guard !isTerminating else { return }
        for target in targets {
            guard let window = window(withID: target.windowID),
                  !window.isClosing,
                  let workspace = window.workspaceManager.activeWorkspace,
                  workspace.id == target.workspaceID
            else { continue }
            await window.agentModeViewModel.agentSessionLinkRefreshSubagentCensus(for: workspace)
        }
    }

    // MARK: - Prepared saved runtime forwarding (MainActor -> Coordinator)

    func observeAgentHostDrainRecovery(_ drain: AgentSessionHostDrainRuntime) {
        let host = agentSessionLinksHost
        Task {
            await host.observeAgentHostDrainRecovery(drain)
        }
    }

    func retryRetainedAgentHostDrain(warningID: String) async {
        await agentSessionLinksHost.retryRetainedAgentHostDrain(warningID: warningID)
    }

    func hasPreparedRuntime(_ sessionID: UUID) -> Bool {
        if agentSessionLinksHost.hasPreparedRuntimeHint(sessionID) {
            return true
        }
        return agentRuntimeStore.directory.entries(forSessionID: sessionID).contains {
            $0.isRetainedChild || $0.isRetiring
        }
    }

    func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool {
        let inserted = agentSessionLinksHost.recordPreparedRuntimeVisitClaim(sessionID)
        if inserted {
            preparedOversightUIVisits.insert(sessionID)
        }
        return inserted
    }

    func finishPreparedRuntimeVisit(_ sessionID: UUID) {
        agentSessionLinksHost.recordPreparedRuntimeVisitFinish(sessionID)
        preparedOversightUIVisits.remove(sessionID)
        notifyAgentSessionLinkTopologyChanged()
    }

    func beginRuntimeVisitIntent(_ sessionID: UUID) -> UUID? {
        guard let ticket = agentSessionLinksHost.recordRuntimeVisitIntentBegin(sessionID) else { return nil }
        canonicalDeferredVisitTickets[sessionID] = ticket
        return ticket
    }

    func isRuntimeVisitIntentCurrent(_ sessionID: UUID, intent: UUID?) -> Bool {
        agentSessionLinksHost.isRuntimeVisitIntentCurrentNonisolated(sessionID, intent: intent)
    }

    func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @MainActor () async -> Void) {
        queuePreparedRuntimeVisit(sessionID, intent: beginRuntimeVisitIntent(sessionID), resume: resume)
    }

    func queuePreparedRuntimeVisit(_ sessionID: UUID, intent: UUID?, resume: @escaping @MainActor () async -> Void) {
        let host = agentSessionLinksHost
        Task {
            await host.queuePreparedRuntimeVisitFromMain(sessionID, intent: intent, resume: resume)
        }
    }

    func projectDelegationPlacement(_ writer: AgentSessionRuntimeStore.Writer) {
        let host = agentSessionLinksHost
        Task {
            await host.projectDelegationPlacement(writer)
        }
    }

    func beginPreparedOversightPreparation(_ id: UUID) {
        preparedOversightPreparationInFlight[id, default: 0] += 1
        agentSessionLinksHost.recordManagerPreparedOversightPreparationBegin(id)
    }

    func endPreparedOversightPreparation(_ id: UUID) {
        let count = preparedOversightPreparationInFlight[id, default: 0]
        if count <= 1 {
            preparedOversightPreparationInFlight.removeValue(forKey: id)
        } else {
            preparedOversightPreparationInFlight[id] = count - 1
        }
        let reachedZero = agentSessionLinksHost.recordManagerPreparedOversightPreparationEnd(id)
        if count <= 1 || reachedZero {
            let host = agentSessionLinksHost
            Task {
                await host.notifyPreparedOversightPreparationEnded(id)
            }
        }
    }

    func checkSavedOversightTarget(_ sessionID: UUID) async -> SavedOversightPreparationFailure? {
        await agentSessionLinksHost.checkSavedOversightTarget(sessionID)
    }

    func retainChildControl(_ command: AgentSessionRuntimeStore.Command, host: AgentSessionRuntimeHost) {
        let coordinator = agentSessionLinksHost
        Task {
            await coordinator.retainChildControl(command, host: host)
        }
    }

    func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool = false) async -> Bool {
        await agentSessionLinksHost.releasePreparedOversightOwnerForVisit(
            sessionID: sessionID,
            preparingReplacement: preparingReplacement
        )
    }

    func schedulePreparedOversightCleanup() {
        guard !isTerminating else { return }
        let host = agentSessionLinksHost
        let previous = preparedOversightCleanupTask
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await host.runPreparedOversightCleanup()
            _ = self
        }
        preparedOversightCleanupTask = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.preparedOversightCleanupTask == task {
                self?.preparedOversightCleanupTask = nil
            }
        }
    }

    // MARK: - Canonical metadata & MainActor candidate reads

    var oversightMetadataWorkspaceIDs: Set<UUID> {
        agentSessionLinksHost.oversightMetadataWorkspaceIDsSnapshot
    }

    func publishCanonicalOversightMetadata(_ records: [DomainWorkspaceSnapshot]) {
        guard !records.isEmpty, !isTerminating else { return }
        operatorPresenceIndex.committedTabsChanged(records: records)
        let host = agentSessionLinksHost
        Task {
            await host.publishCanonicalOversightMetadata(records, notifyOperatorPresence: false)
        }
    }

    func agentSessionLinkCandidates(includeLocation: Bool = true) -> [AgentSessionLinkEndpointCandidate] {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled {
                AgentSessionLinkCatalogReadProbe.record(0)
                if includeLocation { AgentSessionLinkCatalogReadProbe.record(1) }
            }
        #endif
        guard !isTerminating else { return [] }
        let independent = agentSessionLinksHost.cachedIndependentCandidates(includeLocation: includeLocation)
        #if DEBUG
            let independentEndpoints = Set(independent.map(\.domainEndpoint))
            var candidates = independent
            for window in allWindows where !window.isClosing {
                guard modelRoutingWindow(withID: window.windowID) === window else { continue }
                candidates.append(
                    contentsOf: window.agentModeViewModel
                        .agentSessionLinkCandidates(isWindowClosing: false, includeLocation: includeLocation)
                        .filter { !independentEndpoints.contains($0.domainEndpoint) }
                )
            }
            return candidates
        #else
            return independent
        #endif
    }

    func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
        for window in allWindows where !window.isClosing {
            window.agentModeViewModel.agentSessionLinkPublishCreatorNames(names)
        }
    }

    func agentSessionLinkSheetWindow(windowID: Int) -> NSWindow? {
        allWindows.first(where: { $0.windowID == windowID })?.nsWindow
    }

    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled, includeLocation { AgentSessionLinkCatalogReadProbe.record(1) }
        #endif
        let independent = agentSessionLinksHost.cachedIndependentCandidates(includeLocation: includeLocation)
        if let match = independent.first(where: { $0.domainEndpoint == endpoint }) {
            return match
        }
        #if DEBUG
            guard let window = modelRoutingWindow(withID: endpoint.windowID),
                  let candidate = window.agentModeViewModel.agentSessionLinkCandidate(
                      for: endpoint, includeLocation: includeLocation
                  )
            else { return nil }
            return candidate
        #else
            return nil
        #endif
    }

    func agentSessionLinkCandidates(
        forSessionIDs sessionIDs: Set<UUID>, includeLocation: Bool
    ) -> [UUID: [AgentSessionLinkEndpointCandidate]] {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled {
                AgentSessionLinkCatalogReadProbe.record(0)
                if includeLocation { AgentSessionLinkCatalogReadProbe.record(1) }
            }
        #endif
        var result = Dictionary(uniqueKeysWithValues: sessionIDs.map { ($0, [AgentSessionLinkEndpointCandidate]()) })
        guard !isTerminating else { return result }
        let independent = agentSessionLinksHost.cachedIndependentCandidates(includeLocation: includeLocation)
        var independentEndpoints: Set<DomainAgentSessionLinkEndpointIdentity> = []
        for candidate in independent where sessionIDs.contains(candidate.sessionID) {
            result[candidate.sessionID, default: []].append(candidate)
            independentEndpoints.insert(candidate.domainEndpoint)
        }
        #if DEBUG
            for window in allWindows where !window.isClosing {
                guard modelRoutingWindow(withID: window.windowID) === window else { continue }
                let local = window.agentModeViewModel.agentSessionLinkCandidates(
                    forSessionIDs: sessionIDs, includeLocation: includeLocation
                )
                for sessionID in sessionIDs {
                    result[sessionID, default: []] += (local[sessionID] ?? []).filter {
                        !independentEndpoints.contains($0.domainEndpoint)
                    }
                }
            }
        #endif
        return result
    }

    func agentSessionLinkRefreshSubagentCensus(
        for candidates: [AgentSessionLinkEndpointCandidate]
    ) async {
        await agentSessionLinksHost.agentSessionLinkRefreshSubagentCensus(for: candidates)
    }

    func agentSessionLinkForgetDeletedSubagent(_ sessionID: UUID) {
        guard !isTerminating else { return }
        let host = agentSessionLinksHost
        Task {
            await host.forgetDeletedSubagentRuntimeOnly(sessionID)
        }
        for window in allWindows where !window.isClosing {
            window.agentModeViewModel.agentSessionLinkForgetDeletedSubagent(sessionID)
        }
    }

    // MARK: - Run catalog forwarding (ServerNetworkManager -> Coordinator)

    enum SelfConfigureWakeResolution: Sendable {
        case resolved(Bool)
        case needsDebugFallback
    }

    @AgentSessionActor
    static func canListSelfConfigureWakeOnSessionActor(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        runID: UUID
    ) -> SelfConfigureWakeResolution {
        guard !AgentSessionLinkRuntimeBridge.shared.isFrozenForShutdown,
              GlobalSettingsStore.sharedSessionSettings().allowsSelfWakeConfiguration()
        else { return .resolved(false) }
        if case let .unique(writer) = AgentSessionRuntimeStore.shared.resolveWriter(
            sessionID: endpoint.sessionID,
            expectedWorkspaceID: endpoint.workspaceID
        ),
            writer.scope.executableHost?.isCanonicalIndependentHost == true,
            writer.scope.executableHost?.routeID == endpoint.windowID,
            writer.scope.linkExecution != nil
        {
            guard let session = writer.scope.sessions[endpoint.tabID],
                  session.runID == runID,
                  session.activeAgentSessionID == endpoint.sessionID,
                  session.bindingTransitionGeneration == endpoint.bindingTransitionGeneration
            else { return .resolved(false) }
            return .resolved(session.parentSessionID == nil)
        }
        #if DEBUG
            return .needsDebugFallback
        #else
            return .resolved(false)
        #endif
    }

    #if DEBUG
        private static func debugSelfConfigureWakeFallbackScope(
            windowID: Int
        ) -> (AgentSessionRuntimeStore, AgentSessionRuntimeStore.Scope?) {
            let fallback = shared.modelRoutingWindow(withID: windowID)
                .flatMap { $0.isClosing ? nil : $0.agentModeViewModel.runtimeSessionStore }
            return (shared.agentRuntimeStore, fallback)
        }

        nonisolated static func canListSelfConfigureWakeDebugFallback(
            for endpoint: DomainAgentSessionLinkEndpointIdentity,
            runID: UUID
        ) async -> Bool {
            let (store, fallbackScope) = await debugSelfConfigureWakeFallbackScope(windowID: endpoint.windowID)
            guard let fallbackScope else { return false }
            return await store.w25CanListSelfConfigureWake(
                endpoint: endpoint,
                runID: runID,
                fallbackScope: fallbackScope
            )
        }
    #endif

    /// Catalog visibility only. The tool revalidates the caller and route at mutation time.
    nonisolated static func canListSelfConfigureWake(
        for endpoint: DomainAgentSessionLinkEndpointIdentity,
        runID: UUID
    ) async -> Bool {
        guard !AgentSessionLinkRuntimeBridge.shared.isFrozenForShutdown,
              GlobalSettingsStore.sharedSessionSettings().allowsSelfWakeConfiguration()
        else { return false }
        let resolution = await AgentSessionActor.run {
            canListSelfConfigureWakeOnSessionActor(for: endpoint, runID: runID)
        }
        switch resolution {
        case let .resolved(allowed):
            return allowed
        case .needsDebugFallback:
            #if DEBUG
                return await canListSelfConfigureWakeDebugFallback(for: endpoint, runID: runID)
            #else
                return false
            #endif
        }
    }

    func agentSessionLinkPublishRunCatalogProjection(
        _ projection: AgentSessionLinkRunCatalogProjection
    ) {
        let host = agentSessionLinksHost
        Task {
            await host.publishRunCatalogProjection(projection)
        }
    }

    func agentSessionLinkMatchWindowRelistCandidates(
        _ candidates: [(routeID: Int, tabID: UUID)],
        sessionID: UUID
    ) async -> [Bool] {
        await agentSessionLinksHost.matchWindowRelistCandidates(candidates, sessionID: sessionID)
    }

    func agentSessionLinkLegacyRunCatalogEndpoint(
        runID: UUID,
        windowID: Int,
        tabID: UUID
    ) async -> (connectionID: UUID, endpoint: DomainAgentSessionLinkEndpointIdentity)? {
        await agentSessionLinksHost.legacyRunCatalogEndpoint(runID: runID, windowID: windowID, tabID: tabID)
    }

    // MARK: - Launch restoration inputs (MainActor reads)

    func agentSessionLinkComposeTabDescriptors() -> [AgentSessionLinkComposeTabDescriptor] {
        guard !isTerminating else { return [] }
        var descriptors: [AgentSessionLinkComposeTabDescriptor] = []
        for window in allWindows where !window.isClosing {
            descriptors.append(contentsOf: window.agentModeViewModel.agentSessionLinkComposeTabDescriptors())
        }
        return descriptors
    }

    private func agentSessionLinkDiscoveryStatesSnapshotOnly() -> [AgentSessionLinkDiscoveryState] {
        guard !isTerminating else { return [] }
        return allWindows.compactMap { window in
            guard !window.isClosing else { return nil }
            let state = window.agentModeViewModel.agentSessionLinkDiscoveryState
            // A failed assignment can leave a window without an activation to finish discovery.
            // Keep pending restores and every started epoch in the barrier.
            if state.epoch.generation == 0, window.workspaceManager.activeWorkspaceID == nil,
               !window.hasUnfinishedRestoreExecution
            {
                return nil
            }
            return state
        }
    }

    func agentSessionLinkDiscoveryStates() -> [AgentSessionLinkDiscoveryState] {
        syncAgentSessionLinksHostTopologySnapshot()
        return agentSessionLinkDiscoveryStatesSnapshotOnly()
    }

    func agentSessionLinkRestoreTopologyState() -> AgentSessionOversightRestoreTopologyState {
        agentSessionOversightRestoreTopologyState
    }

    func agentSessionLinkRequestRestorationHydration(sessionIDs: Set<UUID>) {
        guard !isTerminating, !sessionIDs.isEmpty else { return }
        for window in allWindows where !window.isClosing {
            window.agentModeViewModel.agentSessionLinkRequestRestorationHydration(sessionIDs: sessionIDs)
        }
    }

    func agentSessionLinkPublishPersistencePresentation(
        _ presentation: AgentSessionOversightPersistencePresentation
    ) {
        guard !isTerminating else { return }
        for window in allWindows where !window.isClosing {
            window.agentModeViewModel.agentSessionLinkApplyPersistencePresentation(presentation)
        }
    }

    // MARK: - Attachment and lifecycle invalidation

    /// Attaches the process-wide bridge to this manager's `AgentSessionLinksHostCoordinator`.
    /// Uses an async `Task` hop so `@MainActor` `WindowStatesManager` stays valid both today and
    /// after W4 flips the bridge and coordinator to `@AgentSessionActor`.
    func attachAgentSessionLinkBridge() {
        let host = agentSessionLinksHost
        syncAgentSessionLinksHostTopologySnapshot()
        Task {
            await AgentSessionLinkRuntimeBridge.shared.attach(host: host)
        }
    }

    /// Republishes the outer restore topology to the launch coordinator.
    func notifyAgentSessionLinkTopologyChanged() {
        guard !isTerminating else { return }
        syncAgentSessionLinksHostTopologySnapshot()
        Task {
            await AgentSessionLinkRuntimeBridge.shared.noteTopologyMayHaveChanged()
        }
        shadowCompareSessionLinkPlacements()
    }

    /// Window close/unregister. Revokes every link with either endpoint in that window.
    func invalidateAgentSessionLinks(forClosedWindowID windowID: Int) {
        guard !isTerminating else { return }
        syncAgentSessionLinksHostTopologySnapshot()
        Task {
            await AgentSessionLinkRuntimeBridge.shared.invalidateWindow(windowID, reason: .windowClosed)
        }
    }

    /// Workspace switch on one window. Only links bound to the window's previous workspace are
    /// revoked; links held by other windows on that workspace survive.
    func invalidateAgentSessionLinks(forWindowID windowID: Int, leavingWorkspaceID workspaceID: UUID) {
        guard !isTerminating else { return }
        syncAgentSessionLinksHostTopologySnapshot()
        let shouldPark = !workspaceActivityCoordinator.isDeleting(workspaceID: workspaceID)
        Task {
            if shouldPark {
                await AgentSessionLinkRuntimeBridge.shared.noteOversightWorkspaceSwitching(
                    windowID: windowID,
                    workspaceID: workspaceID
                )
            }
            await AgentSessionLinkRuntimeBridge.shared.invalidateWorkspace(
                workspaceID,
                windowID: windowID,
                reason: .workspaceSwitched
            )
        }
    }
}
