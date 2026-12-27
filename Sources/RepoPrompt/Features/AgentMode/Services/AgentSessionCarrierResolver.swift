import Foundation
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// One synchronous view of presented identities and every physical claim touching them. This is
/// request-local evidence, never a cache or authority retained across an await or mutation.
@AgentSessionActor
enum AgentSessionCarrierResolver {
    /// Evidence for projecting an already acknowledged workspace group-order edit. Only the exact
    /// before/after rank may differ; every other carrier and placement conflict remains visible.
    struct AcknowledgedGroupOrder {
        let workspaceID: UUID
        let tabID: UUID
        let group: String
        let before: Int?
        let after: Int?
    }

    struct Observation {
        let window: WindowState
        let workspaceID: UUID
        let workspaceName: String
        let sessionID: UUID
        let tab: ComposeTabState
        let stashedTabID: UUID?
        let entry: AgentSessionIndexEntry?
        let hasCurrentMetadataOwner: Bool
    }

    struct MetadataObservation {
        let window: WindowState
        let workspaceID: UUID
        let entry: AgentSessionIndexEntry
    }

    @AgentSessionActor
    struct RuntimeOwner {
        let location: Observation
        let writer: AgentSessionRuntimeStore.Writer
        var session: AgentTabSession {
            writer.session
        }

        var binding: AgentSessionRestorationBindingToken {
            writer.restoration
        }

        func matches(_ other: Self) -> Bool {
            writer.isCurrent && other.writer.isCurrent
                && location.window === other.location.window && session === other.session
                && location.workspaceID == other.location.workspaceID
                && location.tab.id == other.location.tab.id && binding == other.binding
        }
    }

    enum RuntimeWriterRejection: Equatable {
        case unavailable(AgentSessionRuntimeStore.Unavailable)
        case conflicting
    }

    struct Snapshot {
        var rows: [Observation] = []
        var ambiguousSessionIDs: Set<UUID> = []
        var contradictoryCarrierSessionIDs: Set<UUID> = []
        var placementConflictSessionIDs: Set<UUID> = []
        var metadata: [UUID: [MetadataObservation]] = [:]
        var uniqueLocations: [UUID: Observation] = [:]
        /// Equal replicas are readable, but no synchronous canonical write owner is established.
        var replicatedSessionIDs: Set<UUID> = []
        /// One exact bound payload owner; agreeing presentation replicas remain replicated.
        var uniqueRuntimeOwners: [UUID: RuntimeOwner] = [:]
        /// Live claims rejected by the writer authority are not absence. A cold-mutation fallback
        /// must not use a readable metadata location to route around these refusals.
        var runtimeWriterRejections: [UUID: RuntimeWriterRejection] = [:]
        /// Liveness states from the same per-window binding census that proved `uniqueRuntimeOwners`,
        /// so a caller needing both never builds a second census in the same synchronous read.
        var runtimeStatesByWindow: [ObjectIdentifier: [UUID: AgentModeViewModel.AuthoritativeLiveSessionState]] = [:]
        var claimedWorkspaceIDs: [UUID: Set<UUID>] = [:]
        var sessionIDs: Set<UUID> = []
        var bindingClaimDescriptions: [UUID: Set<String>] = [:]
        fileprivate var fences: [WindowFence] = []

        /// Agreement across windows is useful evidence for reads. It never confers
        /// write access. Only the current runtime binding can identify a presenter.
        fileprivate func hasConsistentClaims(sessionID: UUID, workspaceID: UUID) -> Bool {
            !ambiguousSessionIDs.contains(sessionID) && runtimeWriterRejections[sessionID] == nil
                && affectedWorkspaceIDs(for: sessionID).allSatisfy { $0 == workspaceID }
        }

        @AgentSessionActor
        func agrees(sessionID: UUID, workspaceID: UUID) -> Bool {
            hasConsistentClaims(sessionID: sessionID, workspaceID: workspaceID) && isCurrent()
        }

        @AgentSessionActor
        func agreesAsync(sessionID: UUID, workspaceID: UUID) async -> Bool {
            guard hasConsistentClaims(sessionID: sessionID, workspaceID: workspaceID) else { return false }
            return await isCurrentAsync()
        }

        @AgentSessionActor
        func presenter(sessionID: UUID, workspaceID: UUID, tabID: UUID? = nil) -> RuntimeOwner? {
            guard agrees(sessionID: sessionID, workspaceID: workspaceID) else { return nil }
            return matchingPresenter(sessionID: sessionID, workspaceID: workspaceID, tabID: tabID)
        }

        @AgentSessionActor
        fileprivate func matchingPresenter(sessionID: UUID, workspaceID: UUID, tabID: UUID?) -> RuntimeOwner? {
            guard let owner = uniqueRuntimeOwners[sessionID], owner.writer.isCurrent,
                  owner.location.workspaceID == workspaceID,
                  tabID == nil || owner.location.tab.id == tabID
            else { return nil }
            let windowCurrent = !owner.location.window.isClosingSnapshot
                && owner.location.window.workspaceManager.w25_carrierSnapshot().activeWorkspaceID == workspaceID
            return windowCurrent ? owner : nil
        }

        @AgentSessionActor
        func presenterAsync(sessionID: UUID, workspaceID: UUID, tabID: UUID? = nil) async -> RuntimeOwner? {
            guard await agreesAsync(sessionID: sessionID, workspaceID: workspaceID),
                  let owner = uniqueRuntimeOwners[sessionID], owner.writer.isCurrent,
                  owner.location.workspaceID == workspaceID,
                  tabID == nil || owner.location.tab.id == tabID
            else { return nil }
            let window = owner.location.window
            let windowCurrent = await MainActor.run {
                !window.isClosing && window.workspaceManager.activeWorkspaceID == workspaceID
            }
            return windowCurrent ? owner : nil
        }

        func bindingConflictDetail(for sessionID: UUID) -> String? {
            if runtimeWriterRejections[sessionID] == .conflicting {
                return "More than one runtime claim or a mismatched workspace prevents selecting a writer."
            }
            guard ambiguousSessionIDs.contains(sessionID) else { return nil }
            let claims = bindingClaimDescriptions[sessionID, default: []].sorted()
            guard !claims.isEmpty else { return "More than one physical or runtime binding claims this session." }
            let suffix = claims.count > 8 ? "; plus \(claims.count - 8) additional claims" : ""
            return "More than one physical or runtime binding claims this session. Competing carriers: "
                + claims.prefix(8).joined(separator: "; ") + suffix
        }

        func affectedWorkspaceIDs(for sessionID: UUID) -> Set<UUID> {
            Set(metadata[sessionID, default: []].map(\.workspaceID))
                .union(claimedWorkspaceIDs[sessionID] ?? [])
        }

        @AgentSessionActor
        func isCurrent() -> Bool {
            fences.allSatisfy { fence in
                let vm = fence.window.agentModeViewModel
                let indexSnapshot = vm.sessionIndexStore.w25_snapshot()
                let presentationSnapshot = vm.w25_presentationWindowState.withLock { $0 }
                return fence.runtimeIsCurrent() && !fence.window.isClosingSnapshot
                    && fence.window.workspaceManager.w25_carrierSnapshot().activeWorkspaceID == fence.workspaceID
                    && indexSnapshot.owner == fence.owner
                    && indexSnapshot.latestOwner == fence.latestOwner
                    && presentationSnapshot.isAwaitingWorkspaceAdoption == fence.isAwaitingWorkspaceAdoption
                    && indexSnapshot.ownerValidatedSessionListCacheReady == fence.sessionListCacheReady
            }
        }

        @AgentSessionActor
        func isCurrentAsync() async -> Bool {
            let capturedFences = fences
            let windowsAreCurrent = await MainActor.run {
                Self.fencesAreCurrentOnMain(capturedFences)
            }
            return windowsAreCurrent && capturedFences.allSatisfy { $0.runtimeIsCurrent() }
        }

        @MainActor
        private static func fencesAreCurrentOnMain(_ fences: [WindowFence]) -> Bool {
            fences.allSatisfy { fence in
                let viewModel = fence.window.agentModeViewModel
                let store = viewModel.sessionIndexStore
                return !fence.window.isClosing
                    && fence.window.workspaceManager.activeWorkspaceID == fence.workspaceID
                    && store.sessionIndexOwner == fence.owner
                    && store.latestSessionIndexOwner == fence.latestOwner
                    && viewModel.isAwaitingWorkspaceAdoption == fence.isAwaitingWorkspaceAdoption
                    && store.ownerValidatedSessionListCacheReady == fence.sessionListCacheReady
            }
        }
    }

    fileprivate struct WindowFence: @unchecked Sendable {
        let window: WindowState
        let workspaceID: UUID?
        let owner: AgentModeViewModel.SessionIndexOwner?
        let latestOwner: AgentModeViewModel.SessionIndexOwner?
        let isAwaitingWorkspaceAdoption: Bool
        let sessionListCacheReady: Bool
        let scopeID: UUID
        let scopePending: Bool

        @AgentSessionActor
        func runtimeIsCurrent() -> Bool {
            let scope = window.agentModeViewModel.w25_currentRuntimeScope
            return scope.id == scopeID && scope.isAwaitingWorkspaceAdoption == scopePending
        }
    }

    private struct PhysicalKey: Hashable {
        let workspaceID: UUID
        let tabID: UUID
        let stashedTabID: UUID?
    }

    private struct LiveAddress: Hashable {
        let workspaceID: UUID?
        let tabID: UUID
    }

    private struct Placement: Equatable {
        let workspaceID: UUID
        let parentSessionID: UUID?
        let createdByOverseerSessionID: UUID?
        let organizationalParentID: UUID?
        let delegationScopeID: UUID?

        init(_ observation: MetadataObservation) {
            workspaceID = observation.workspaceID
            parentSessionID = observation.entry.parentSessionID
            createdByOverseerSessionID = observation.entry.createdByOverseerSessionID
            organizationalParentID = observation.entry.organizationalParentID
            delegationScopeID = observation.entry.delegationScopeID
        }
    }

    private struct Presentation: Equatable {
        let name: String
        let workspaceName: String?
        let isPinned: Bool
        let pinnedOrder: Int?
        let group: String?
        var groupOrder: Int?

        init(_ tab: ComposeTabState, workspaceName: String?) {
            name = tab.name
            self.workspaceName = workspaceName
            isPinned = tab.isPinned
            pinnedOrder = tab.pinnedOrder
            group = tab.sidebarGroup
            groupOrder = tab.sidebarGroupOrder
        }
    }

    private struct PhysicalEvidence {
        let key: PhysicalKey
        let presentation: Presentation
        var sourceWindows: Set<ObjectIdentifier>
    }

    private struct MainPhase1Window: @unchecked Sendable {
        let window: WindowState
        let windowID: Int
        let workspace: WorkspaceModel?
        let owner: AgentModeViewModel.SessionIndexOwner?
        let latestOwner: AgentModeViewModel.SessionIndexOwner?
        let isAwaitingWorkspaceAdoption: Bool
        let sessionListCacheReady: Bool
        let validOwner: Bool
        let ownerEntries: [UUID: AgentSessionIndexEntry]
        let runtimeScope: AgentSessionRuntimeStore.Scope
        let discoveredIDs: Set<UUID>
    }

    private struct MainPhase3Carrier: @unchecked Sendable {
        let carrier: WorkspaceManagerViewModel.SessionCarrier
        let workspaceName: String?
        let preferredActiveID: UUID?
        let preferredStashedID: UUID?
    }

    private struct MainPhase3Result: @unchecked Sendable {
        let allTabIDs: Set<UUID>
        let carriersByWindow: [ObjectIdentifier: [MainPhase3Carrier]]
    }

    private struct MainCensusResult: @unchecked Sendable {
        let statesByWindow: [ObjectIdentifier: [UUID: AgentModeViewModel.AuthoritativeLiveSessionState]]
    }

    @MainActor
    private static func capturePhase1OnMain(
        windows: [WindowState],
        discoverIDs: Bool
    ) -> [MainPhase1Window] {
        var seenWindows: Set<ObjectIdentifier> = []
        let openWindows = windows.filter { !$0.isClosing && seenWindows.insert(ObjectIdentifier($0)).inserted }
        return openWindows.map { window in
            let manager = window.workspaceManager
            let workspace = manager.activeWorkspace
            let vm = window.agentModeViewModel
            let store = vm.sessionIndexStore
            let owner = store.sessionIndexOwner
            let isAwaitingWorkspaceAdoption = vm.isAwaitingWorkspaceAdoption
            let sessionListCacheReady = store.ownerValidatedSessionListCacheReady
            let validOwner = !isAwaitingWorkspaceAdoption
                && (owner.map { $0.workspaceID == workspace?.id && store.isOwnerCurrent($0) } ?? false)
            let ownerEntries = validOwner ? store.ownerValidatedSessionIndex : [:]
            var discovered: Set<UUID> = []
            if discoverIDs {
                discovered.formUnion(vm.ownerValidatedSessionIndex.keys)
                if let workspace {
                    for tab in workspace.composeTabs {
                        if let id = tab.activeAgentSessionID { discovered.insert(id) }
                    }
                    for stash in workspace.stashedTabs {
                        if let id = stash.tab.activeAgentSessionID { discovered.insert(id) }
                    }
                }
            }
            return MainPhase1Window(
                window: window,
                windowID: window.windowID,
                workspace: workspace,
                owner: owner,
                latestOwner: store.latestSessionIndexOwner,
                isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption,
                sessionListCacheReady: sessionListCacheReady,
                validOwner: validOwner,
                ownerEntries: ownerEntries,
                runtimeScope: vm.runtimeSessionStore,
                discoveredIDs: discovered
            )
        }
    }

    @MainActor
    private static func capturePhase3OnMain(
        windows: [WindowState],
        validOwnerByWindow: [ObjectIdentifier: Bool],
        activeWorkspaceIDByWindow: [ObjectIdentifier: UUID?],
        ids: Set<UUID>,
        initialTabIDs: Set<UUID>
    ) -> MainPhase3Result {
        var allTabIDs = initialTabIDs
        var directByWindow: [ObjectIdentifier: [WorkspaceManagerViewModel.SessionCarrier]] = [:]
        for window in windows {
            let direct = window.workspaceManager.sessionCarriers(sessionIDs: ids)
            allTabIDs.formUnion(direct.map(\.tab.id))
            directByWindow[ObjectIdentifier(window)] = direct
        }
        var carriersByWindow: [ObjectIdentifier: [MainPhase3Carrier]] = [:]
        for window in windows {
            let key = ObjectIdentifier(window)
            let vm = window.agentModeViewModel
            let store = vm.sessionIndexStore
            let hasCurrentOwner = validOwnerByWindow[key] ?? false
            let activeWorkspaceID = activeWorkspaceIDByWindow[key] ?? nil
            let direct = directByWindow[key] ?? []
            let additional = window.workspaceManager.sessionCarriers(
                sessionIDs: [], tabIDs: allTabIDs, excludingSessionIDs: ids
            )
            carriersByWindow[key] = (direct + additional).map { carrier in
                let tab = carrier.tab
                let isActiveWorkspace = carrier.workspaceID == activeWorkspaceID
                let preferredActiveID: UUID? = if isActiveWorkspace, carrier.stashedTabID == nil, hasCurrentOwner, tab.activeAgentSessionID == nil {
                    vm.preferredActiveSidebarEntry(for: tab.id, tabName: tab.name, workspaceID: carrier.workspaceID)?.id
                } else {
                    nil
                }
                let preferredStashedID: UUID? = if isActiveWorkspace, carrier.stashedTabID != nil, hasCurrentOwner, tab.activeAgentSessionID == nil {
                    AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                        for: tab.id, tabName: tab.name, entries: store.ownerValidatedEntries(forTabID: tab.id)
                    )?.id
                } else {
                    nil
                }
                return MainPhase3Carrier(
                    carrier: carrier,
                    workspaceName: window.workspaceManager.workspace(withID: carrier.workspaceID)?.name,
                    preferredActiveID: preferredActiveID,
                    preferredStashedID: preferredStashedID
                )
            }
        }
        return MainPhase3Result(allTabIDs: allTabIDs, carriersByWindow: carriersByWindow)
    }

    @MainActor
    private static func captureCensusOnMain(
        windows: [WindowState],
        ownerIDs: Set<UUID>
    ) -> MainCensusResult {
        let pairs = windows.map { window in
            (ObjectIdentifier(window), window.agentModeViewModel.authoritativeLiveSessionCensus(for: ownerIDs).states)
        }
        return MainCensusResult(statesByWindow: Dictionary(pairs, uniquingKeysWith: { first, _ in first }))
    }

    private static func capturePhase1FromSnapshots(
        windows: [WindowState],
        discoverIDs: Bool
    ) -> [MainPhase1Window] {
        var seenWindows: Set<ObjectIdentifier> = []
        let openWindows = windows.filter { !$0.isClosingSnapshot && seenWindows.insert(ObjectIdentifier($0)).inserted }
        return openWindows.map { window in
            let workspaceSnapshot = window.workspaceManager.w25_carrierSnapshot()
            let workspace = workspaceSnapshot.activeWorkspace
            let vm = window.agentModeViewModel
            let indexSnapshot = vm.sessionIndexStore.w25_snapshot()
            let presentationSnapshot = vm.w25_presentationWindowState.withLock { $0 }
            let owner = indexSnapshot.owner
            let isAwaitingWorkspaceAdoption = presentationSnapshot.isAwaitingWorkspaceAdoption
            let sessionListCacheReady = indexSnapshot.ownerValidatedSessionListCacheReady
            let validOwner = !isAwaitingWorkspaceAdoption
                && (owner.map { $0.workspaceID == workspace?.id && indexSnapshot.isOwnerCurrent } ?? false)
            let ownerEntries = validOwner ? indexSnapshot.ownerValidatedSessionIndex : [:]
            var discovered: Set<UUID> = []
            if discoverIDs {
                discovered.formUnion(indexSnapshot.ownerValidatedSessionIndex.keys)
                if let workspace {
                    for tab in workspace.composeTabs {
                        if let id = tab.activeAgentSessionID { discovered.insert(id) }
                    }
                    for stash in workspace.stashedTabs {
                        if let id = stash.tab.activeAgentSessionID { discovered.insert(id) }
                    }
                }
            }
            return MainPhase1Window(
                window: window,
                windowID: window.windowID,
                workspace: workspace,
                owner: owner,
                latestOwner: indexSnapshot.latestOwner,
                isAwaitingWorkspaceAdoption: isAwaitingWorkspaceAdoption,
                sessionListCacheReady: sessionListCacheReady,
                validOwner: validOwner,
                ownerEntries: ownerEntries,
                runtimeScope: vm.w25_currentRuntimeScope,
                discoveredIDs: discovered
            )
        }
    }

    private static func capturePhase3FromSnapshots(
        windows: [WindowState],
        validOwnerByWindow: [ObjectIdentifier: Bool],
        activeWorkspaceIDByWindow: [ObjectIdentifier: UUID?],
        scopesByWindow: [ObjectIdentifier: AgentSessionRuntimeStore.Scope],
        ids: Set<UUID>,
        initialTabIDs: Set<UUID>
    ) -> MainPhase3Result {
        var allTabIDs = initialTabIDs
        var directByWindow: [ObjectIdentifier: [WorkspaceManagerViewModel.SessionCarrier]] = [:]
        var snapshotsByWindow: [ObjectIdentifier: WorkspaceManagerViewModel.W25CarrierWorkspaceSnapshot] = [:]
        for window in windows {
            let key = ObjectIdentifier(window)
            let workspaceSnapshot = window.workspaceManager.w25_carrierSnapshot()
            snapshotsByWindow[key] = workspaceSnapshot
            let direct = workspaceSnapshot.sessionCarriers(sessionIDs: ids)
            #if DEBUG
                window.workspaceManager.w25_recordDebugCarrierRowVisits(direct.count)
            #endif
            allTabIDs.formUnion(direct.map(\.tab.id))
            directByWindow[key] = direct
        }
        var carriersByWindow: [ObjectIdentifier: [MainPhase3Carrier]] = [:]
        for window in windows {
            let key = ObjectIdentifier(window)
            guard let workspaceSnapshot = snapshotsByWindow[key] else { continue }
            let entriesByTabID = window.agentModeViewModel.sessionIndexStore.w25_snapshot().entriesByTabID
            let runtimeScope = scopesByWindow[key] ?? window.agentModeViewModel.w25_currentRuntimeScope
            let hasCurrentOwner = validOwnerByWindow[key] ?? false
            let activeWorkspaceID = activeWorkspaceIDByWindow[key] ?? nil
            let direct = directByWindow[key] ?? []
            let additional = workspaceSnapshot.sessionCarriers(
                sessionIDs: [], tabIDs: allTabIDs, excludingSessionIDs: ids
            )
            #if DEBUG
                window.workspaceManager.w25_recordDebugCarrierRowVisits(additional.count)
            #endif
            carriersByWindow[key] = (direct + additional).map { carrier in
                let tab = carrier.tab
                let isActiveWorkspace = carrier.workspaceID == activeWorkspaceID
                let preferredActiveID: UUID?
                if isActiveWorkspace, carrier.stashedTabID == nil, hasCurrentOwner, tab.activeAgentSessionID == nil {
                    let liveSession = runtimeScope.sessions[tab.id]
                    let liveID = liveSession?.persistentSessionBindingIdentity?.workspaceID == carrier.workspaceID
                        ? liveSession?.activeAgentSessionID
                        : nil
                    if liveID == nil, let entries = entriesByTabID[tab.id], !entries.isEmpty {
                        let candidateIDs = Set(entries.map(\.id))
                        var liveTabIDs: Set<UUID> = []
                        for id in candidateIDs {
                            liveTabIDs.formUnion(runtimeScope.liveSessionTabIDs(for: id))
                        }
                        let candidateCarriers = workspaceSnapshot.sessionCarriers(
                            sessionIDs: candidateIDs,
                            tabIDs: liveTabIDs
                        )
                        #if DEBUG
                            window.workspaceManager.w25_recordDebugCarrierRowVisits(candidateCarriers.count)
                        #endif
                        var presentedElsewhere: Set<UUID> = []
                        for other in candidateCarriers {
                            guard other.workspaceID == activeWorkspaceID,
                                  other.stashedTabID == nil,
                                  other.tab.id != tab.id,
                                  let sessionID = runtimeScope.sessions[other.tab.id]?.activeAgentSessionID
                                  ?? other.tab.activeAgentSessionID,
                                  candidateIDs.contains(sessionID)
                            else { continue }
                            presentedElsewhere.insert(sessionID)
                        }
                        let filteredEntries = presentedElsewhere.isEmpty
                            ? entries
                            : entries.filter { !presentedElsewhere.contains($0.id) }
                        preferredActiveID = AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                            for: tab.id, tabName: tab.name, entries: filteredEntries
                        )?.id
                    } else {
                        preferredActiveID = nil
                    }
                } else {
                    preferredActiveID = nil
                }
                let preferredStashedID: UUID? = if isActiveWorkspace, carrier.stashedTabID != nil,
                                                   hasCurrentOwner, tab.activeAgentSessionID == nil,
                                                   let entries = entriesByTabID[tab.id], !entries.isEmpty
                {
                    AgentModeSidebarSessionBuilder.preferredSidebarEntry(
                        for: tab.id, tabName: tab.name, entries: entries
                    )?.id
                } else {
                    nil
                }
                return MainPhase3Carrier(
                    carrier: carrier,
                    workspaceName: workspaceSnapshot.workspace(withID: carrier.workspaceID)?.name,
                    preferredActiveID: preferredActiveID,
                    preferredStashedID: preferredStashedID
                )
            }
        }
        return MainPhase3Result(allTabIDs: allTabIDs, carriersByWindow: carriersByWindow)
    }

    static func authoritativeLiveSessionStatesOffMain(
        for sessionIDs: Set<UUID>,
        in window: WindowState
    ) -> [UUID: AgentModeViewModel.AuthoritativeLiveSessionState] {
        guard !sessionIDs.isEmpty else { return [:] }
        #if DEBUG
            window.agentModeViewModel.w25_recordDebugBindingResolutionBuild()
        #endif
        let scope = window.agentModeViewModel.w25_currentRuntimeScope
        let workspaceSnapshot = window.workspaceManager.w25_carrierSnapshot()
        var liveTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        var visitedLiveClaims = 0
        for id in sessionIDs {
            let liveTabs = scope.liveSessionTabIDs(for: id)
            if !liveTabs.isEmpty {
                liveTabIDsBySessionID[id] = liveTabs
                visitedLiveClaims += liveTabs.count
            }
        }
        let direct = workspaceSnapshot.sessionCarriers(sessionIDs: sessionIDs)
        #if DEBUG
            window.workspaceManager.w25_recordDebugCarrierRowVisits(direct.count)
        #endif
        let tabIDs = Set(direct.map(\.tab.id)).union(liveTabIDsBySessionID.values.flatMap(\.self))
        let additional = workspaceSnapshot.sessionCarriers(
            sessionIDs: [], tabIDs: tabIDs, excludingSessionIDs: sessionIDs
        )
        let allCarriers = direct + additional
        #if DEBUG
            window.workspaceManager.w25_recordDebugCarrierRowVisits(additional.count)
            window.agentModeViewModel.w25_recordDebugBindingClaimRowVisits(max(visitedLiveClaims, allCarriers.count))
        #endif
        var carrierTabIDsBySessionID: [UUID: Set<UUID>] = [:]
        for carrier in allCarriers {
            if let id = carrier.tab.activeAgentSessionID {
                carrierTabIDsBySessionID[id, default: []].insert(carrier.tab.id)
            }
        }
        var states: [UUID: AgentModeViewModel.AuthoritativeLiveSessionState] = [:]
        for id in sessionIDs {
            let liveTabs = liveTabIDsBySessionID[id] ?? []
            let carrierTabs = carrierTabIDsBySessionID[id] ?? []
            let allTabs = liveTabs.union(carrierTabs)
            if allTabs.count > 1 {
                states[id] = .ambiguous
            } else if let tabID = liveTabs.first, let session = scope.sessions[tabID] {
                states[id] = session.runState.isActive ? .running : .idle
            } else {
                states[id] = .notFound
            }
        }
        return states
    }

    /// Pure `@MainActor` carrier check used inside synchronous `@MainActor` stash validation hooks
    /// where hopping to `@AgentSessionActor` is not permitted.
    @MainActor
    static func hasUniqueWritableMainActorCarrier(
        windows: [WindowState],
        sessionID: UUID,
        expectedWindow: WindowState,
        workspaceID: UUID,
        tabID: UUID
    ) -> Bool {
        var seenWindows: Set<ObjectIdentifier> = []
        let openWindows = windows.filter { !$0.isClosing && seenWindows.insert(ObjectIdentifier($0)).inserted }
        guard openWindows.contains(where: { $0 === expectedWindow }),
              expectedWindow.workspaceManager.activeWorkspaceID == workspaceID
        else { return false }
        let activeWorkspaceIDs = Set(openWindows.compactMap { $0.workspaceManager.activeWorkspace?.id })
        var matchedExpected = false
        for window in openWindows {
            let manager = window.workspaceManager
            let activeWorkspaceID = manager.activeWorkspace?.id
            let carriers = manager.sessionCarriers(sessionIDs: [sessionID], tabIDs: [tabID])
            for carrier in carriers {
                let isActiveWorkspace = carrier.workspaceID == activeWorkspaceID
                if !isActiveWorkspace, activeWorkspaceIDs.contains(carrier.workspaceID) { continue }
                let persistedID = carrier.tab.activeAgentSessionID
                if carrier.tab.id == tabID, let persistedID, persistedID != sessionID {
                    return false
                }
                if persistedID == sessionID {
                    guard window === expectedWindow,
                          carrier.workspaceID == workspaceID,
                          carrier.tab.id == tabID,
                          carrier.stashedTabID == nil
                    else { return false }
                    if matchedExpected { return false }
                    matchedExpected = true
                }
            }
        }
        if matchedExpected { return true }
        // Legacy unloaded carrier without persisted session ID: require exact active tab and no conflicting window.
        guard let tab = expectedWindow.workspaceManager.modelRoutingTab(workspaceID: workspaceID, tabID: tabID),
              tab.activeAgentSessionID == nil
        else { return false }
        let vm = expectedWindow.agentModeViewModel
        return vm.ownerValidatedSessionIndex[sessionID]?.tabID == tabID
    }

    static func capture(
        windows: [WindowState], sessionIDs requestedIDs: Set<UUID>? = nil,
        acknowledgedGroupOrders: [UUID: AcknowledgedGroupOrder] = [:],
        includeRuntimeOwners: Bool = false
    ) -> Snapshot {
        let phase1 = capturePhase1FromSnapshots(windows: windows, discoverIDs: requestedIDs == nil)
        let openWindows = phase1.map(\.window)
        let phase2 = resolveIDsAndLiveClaims(phase1: phase1, requestedIDs: requestedIDs)
        let phase3 = capturePhase3FromSnapshots(
            windows: openWindows,
            validOwnerByWindow: phase2.validOwnerByWindow,
            activeWorkspaceIDByWindow: phase2.activeWorkspaceIDByWindow,
            scopesByWindow: phase2.scopesByWindow,
            ids: phase2.ids,
            initialTabIDs: phase2.tabIDs
        )
        var snapshot = assembleSnapshot(
            phase1: phase1,
            phase2: phase2,
            phase3: phase3,
            acknowledgedGroupOrders: acknowledgedGroupOrders
        )
        if includeRuntimeOwners {
            let ownerIDs = requestedIDs ?? snapshot.sessionIDs
            let statesByWindow = Dictionary(
                openWindows.map { window in
                    (ObjectIdentifier(window), authoritativeLiveSessionStatesOffMain(for: ownerIDs, in: window))
                },
                uniquingKeysWith: { first, _ in first }
            )
            snapshot.uniqueRuntimeOwners = runtimeOwners(
                in: &snapshot,
                sessionIDs: ownerIDs,
                scopesByWindow: phase2.scopesByWindow
            )
            snapshot.runtimeStatesByWindow = statesByWindow
        }
        return snapshot
    }

    #if DEBUG
        nonisolated static let test_afterLinkCapture = BoxedTaskLocal<(@Sendable () async -> Void)?>(nil)
    #endif

    /// Windows can publish readiness concurrently with a census. Bound the work even during a full restore.
    static func judgeLink(
        windows: @MainActor @Sendable () -> [WindowState], sessionID: UUID, workspaceID: UUID, tabID: UUID? = nil,
        includeRuntimeOwners: Bool = true, onDrift: (@Sendable (UUID) async -> Void)?
    ) async -> (agrees: Bool, presenter: RuntimeOwner?) {
        for _ in 0 ..< (onDrift == nil ? 1 : 4) {
            let currentWindows = await windows()
            let census = capture(windows: currentWindows, sessionIDs: [sessionID], includeRuntimeOwners: includeRuntimeOwners)
            #if DEBUG
                if let hook = test_afterLinkCapture.get() { await hook() }
            #endif
            guard census.isCurrent() else { continue }
            guard census.hasConsistentClaims(sessionID: sessionID, workspaceID: workspaceID) else { return (false, nil) }
            return (true, census.matchingPresenter(sessionID: sessionID, workspaceID: workspaceID, tabID: tabID))
        }
        await onDrift?(workspaceID)
        return (false, nil)
    }

    /// Reads one chat's evidence and judges it in the same turn. A window can finish loading between two
    /// hops, and evidence judged after that looks outdated although nothing about the chat changed.
    static func judge(
        windows: [WindowState], sessionID: UUID, workspaceID: UUID, tabID: UUID? = nil, includeRuntimeOwners: Bool = true
    ) -> (census: Snapshot, agrees: Bool, presenter: RuntimeOwner?) {
        let census = capture(windows: windows, sessionIDs: [sessionID], includeRuntimeOwners: includeRuntimeOwners)
        let agrees = census.agrees(sessionID: sessionID, workspaceID: workspaceID)
        return (census, agrees, census.presenter(sessionID: sessionID, workspaceID: workspaceID, tabID: tabID))
    }

    static func captureAsync(
        windows: [WindowState], sessionIDs requestedIDs: Set<UUID>? = nil,
        acknowledgedGroupOrders: [UUID: AcknowledgedGroupOrder] = [:],
        includeRuntimeOwners: Bool = false
    ) async -> Snapshot {
        let discoverIDs = requestedIDs == nil
        let phase1 = await MainActor.run {
            capturePhase1OnMain(windows: windows, discoverIDs: discoverIDs)
        }
        let openWindows = phase1.map(\.window)
        let phase2 = resolveIDsAndLiveClaims(phase1: phase1, requestedIDs: requestedIDs)
        let validOwnerByWindow = phase2.validOwnerByWindow
        let activeWorkspaceIDByWindow = phase2.activeWorkspaceIDByWindow
        let ids = phase2.ids
        let initialTabIDs = phase2.tabIDs
        let phase3 = await MainActor.run {
            capturePhase3OnMain(
                windows: openWindows,
                validOwnerByWindow: validOwnerByWindow,
                activeWorkspaceIDByWindow: activeWorkspaceIDByWindow,
                ids: ids,
                initialTabIDs: initialTabIDs
            )
        }
        var snapshot = assembleSnapshot(
            phase1: phase1,
            phase2: phase2,
            phase3: phase3,
            acknowledgedGroupOrders: acknowledgedGroupOrders
        )
        if includeRuntimeOwners {
            let ownerIDs = requestedIDs ?? snapshot.sessionIDs
            let census = await MainActor.run {
                captureCensusOnMain(windows: openWindows, ownerIDs: ownerIDs)
            }
            snapshot.uniqueRuntimeOwners = runtimeOwners(
                in: &snapshot,
                sessionIDs: ownerIDs,
                scopesByWindow: phase2.scopesByWindow
            )
            snapshot.runtimeStatesByWindow = census.statesByWindow
        }
        return snapshot
    }

    private struct Phase2State {
        let ids: Set<UUID>
        let tabIDs: Set<UUID>
        let snapshot: Snapshot
        let entriesByWindow: [ObjectIdentifier: [UUID: AgentSessionIndexEntry]]
        let liveAddresses: [UUID: Set<LiveAddress>]
        let identitiesByTabID: [UUID: Set<UUID>]
        let scopesByWindow: [ObjectIdentifier: AgentSessionRuntimeStore.Scope]
        let validOwnerByWindow: [ObjectIdentifier: Bool]
        let activeWorkspaceIDByWindow: [ObjectIdentifier: UUID?]
    }

    private static func resolveIDsAndLiveClaims(
        phase1: [MainPhase1Window],
        requestedIDs: Set<UUID>?
    ) -> Phase2State {
        let ids: Set<UUID>
        if let requestedIDs {
            ids = requestedIDs
        } else {
            var discovered: Set<UUID> = []
            for item in phase1 {
                discovered.formUnion(item.discoveredIDs)
                for session in item.runtimeScope.sessions.values {
                    if let id = session.activeAgentSessionID { discovered.insert(id) }
                }
            }
            ids = discovered
        }

        var snapshot = Snapshot()
        var entriesByWindow: [ObjectIdentifier: [UUID: AgentSessionIndexEntry]] = [:]
        var tabIDs: Set<UUID> = []
        var liveAddresses: [UUID: Set<LiveAddress>] = [:]
        var identitiesByTabID: [UUID: Set<UUID>] = [:]
        var scopesByWindow: [ObjectIdentifier: AgentSessionRuntimeStore.Scope] = [:]
        var validOwnerByWindow: [ObjectIdentifier: Bool] = [:]
        var activeWorkspaceIDByWindow: [ObjectIdentifier: UUID?] = [:]

        for item in phase1 {
            let windowKey = ObjectIdentifier(item.window)
            scopesByWindow[windowKey] = item.runtimeScope
            // An empty scope has no directory rows to carry its adoption fence to the window.
            let scopePending = item.runtimeScope.isAwaitingWorkspaceAdoption
            let validOwner = item.validOwner && !scopePending
            validOwnerByWindow[windowKey] = validOwner
            activeWorkspaceIDByWindow[windowKey] = item.workspace?.id
            snapshot.fences.append(WindowFence(
                window: item.window,
                workspaceID: item.workspace?.id,
                owner: item.owner,
                latestOwner: item.latestOwner,
                isAwaitingWorkspaceAdoption: item.isAwaitingWorkspaceAdoption,
                sessionListCacheReady: item.sessionListCacheReady,
                scopeID: item.runtimeScope.id,
                scopePending: scopePending
            ))
            var entries: [UUID: AgentSessionIndexEntry] = [:]
            for id in ids {
                if validOwner, let entry = item.ownerEntries[id], let workspace = item.workspace {
                    entries[id] = entry
                    tabIDs.insert(entry.tabID)
                    snapshot.metadata[id, default: []].append(
                        MetadataObservation(window: item.window, workspaceID: workspace.id, entry: entry)
                    )
                    snapshot.sessionIDs.insert(id)
                }
                let liveTabIDs = item.runtimeScope.liveSessionTabIDs(for: id)
                tabIDs.formUnion(liveTabIDs)
                for tabID in liveTabIDs {
                    guard let session = item.runtimeScope.sessions[tabID],
                          session.activeAgentSessionID == id else { continue }
                    let executionWorkspaceID = session.persistentSessionBindingIdentity?.workspaceID
                    identitiesByTabID[tabID, default: []].insert(id)
                    snapshot.sessionIDs.insert(id)
                    liveAddresses[id, default: []].insert(LiveAddress(workspaceID: executionWorkspaceID, tabID: tabID))
                    snapshot.bindingClaimDescriptions[id, default: []].insert(
                        "live window \(item.windowID), workspace \(executionWorkspaceID?.uuidString ?? "unavailable"), tab \(tabID)"
                    )
                }
            }
            entriesByWindow[windowKey] = entries
        }

        return Phase2State(
            ids: ids,
            tabIDs: tabIDs,
            snapshot: snapshot,
            entriesByWindow: entriesByWindow,
            liveAddresses: liveAddresses,
            identitiesByTabID: identitiesByTabID,
            scopesByWindow: scopesByWindow,
            validOwnerByWindow: validOwnerByWindow,
            activeWorkspaceIDByWindow: activeWorkspaceIDByWindow
        )
    }

    private static func assembleSnapshot(
        phase1: [MainPhase1Window],
        phase2: Phase2State,
        phase3: MainPhase3Result,
        acknowledgedGroupOrders: [UUID: AcknowledgedGroupOrder]
    ) -> Snapshot {
        var snapshot = phase2.snapshot
        let ids = phase2.ids
        var identitiesByTabID = phase2.identitiesByTabID
        var claimDescriptionsByTabID: [UUID: Set<String>] = [:]

        // Read competing live identities at every discovered address, even when the physical
        // carrier there belongs to an inactive workspace or another requested identity.
        for item in phase1 {
            for tabID in phase3.allTabIDs {
                if let session = item.runtimeScope.sessions[tabID],
                   let id = session.activeAgentSessionID
                {
                    let executionWorkspaceID = session.persistentSessionBindingIdentity?.workspaceID
                    identitiesByTabID[tabID, default: []].insert(id)
                    claimDescriptionsByTabID[tabID, default: []].insert(
                        "live window \(item.windowID), workspace \(executionWorkspaceID?.uuidString ?? "unavailable"), tab \(tabID)"
                    )
                }
            }
        }

        let activeWorkspaceIDs = Set(phase1.compactMap { $0.workspace?.id })
        var physical: [UUID: PhysicalEvidence] = [:]
        var physicalKeys: [UUID: Set<PhysicalKey>] = [:]
        for item in phase1 {
            let window = item.window
            let windowKey = ObjectIdentifier(window)
            let activeWorkspaceID = item.workspace?.id
            let entries = phase2.entriesByWindow[windowKey] ?? [:]
            for resolvedCarrier in phase3.carriersByWindow[windowKey] ?? [] {
                let carrier = resolvedCarrier.carrier
                let tab = carrier.tab
                let isActiveWorkspace = carrier.workspaceID == activeWorkspaceID
                if !isActiveWorkspace, activeWorkspaceIDs.contains(carrier.workspaceID) { continue }
                let key = PhysicalKey(workspaceID: carrier.workspaceID, tabID: tab.id, stashedTabID: carrier.stashedTabID)
                var claims: Set<UUID> = []
                if let persistedID = tab.activeAgentSessionID { claims.insert(persistedID) }
                let effectiveID: UUID?
                if isActiveWorkspace {
                    if carrier.stashedTabID == nil {
                        let session = item.runtimeScope.sessions[tab.id]
                        let liveID = session?.persistentSessionBindingIdentity?.workspaceID == carrier.workspaceID
                            ? session?.activeAgentSessionID : nil
                        effectiveID = liveID ?? tab.activeAgentSessionID ?? resolvedCarrier.preferredActiveID
                        if let liveID { claims.insert(liveID) }
                    } else {
                        effectiveID = tab.activeAgentSessionID ?? resolvedCarrier.preferredStashedID
                    }
                    if let effectiveID { claims.insert(effectiveID) }
                } else {
                    effectiveID = nil
                }
                identitiesByTabID[tab.id, default: []].formUnion(claims)
                let workspaceName = resolvedCarrier.workspaceName
                let description = "window \(item.windowID), workspace '\(workspaceName ?? "Unknown")' (\(carrier.workspaceID)), "
                    + "\(carrier.stashedTabID == nil ? "compose" : "stashed") tab \(tab.id)"
                claimDescriptionsByTabID[tab.id, default: []].insert(description)
                for id in claims where ids.contains(id) {
                    snapshot.bindingClaimDescriptions[id, default: []].insert(description)
                    snapshot.sessionIDs.insert(id)
                    snapshot.claimedWorkspaceIDs[id, default: []].insert(carrier.workspaceID)
                    physicalKeys[id, default: []].insert(key)
                    var presentation = Presentation(tab, workspaceName: workspaceName)
                    if let acknowledged = acknowledgedGroupOrders[id] {
                        guard carrier.workspaceID == acknowledged.workspaceID, tab.id == acknowledged.tabID,
                              carrier.stashedTabID == nil, tab.sidebarGroup == acknowledged.group,
                              tab.sidebarGroupOrder == acknowledged.before || tab.sidebarGroupOrder == acknowledged.after
                        else {
                            snapshot.ambiguousSessionIDs.insert(id)
                            continue
                        }
                        presentation.groupOrder = acknowledged.after
                    }
                    let sourceWindow = ObjectIdentifier(window)
                    if var existing = physical[id] {
                        let duplicateInSource = !existing.sourceWindows.insert(sourceWindow).inserted
                        if existing.key != key || duplicateInSource {
                            snapshot.contradictoryCarrierSessionIDs.insert(id)
                            snapshot.ambiguousSessionIDs.insert(id)
                        } else if existing.presentation != presentation {
                            snapshot.ambiguousSessionIDs.insert(id)
                        }
                        physical[id] = existing
                    } else {
                        physical[id] = PhysicalEvidence(key: key, presentation: presentation, sourceWindows: [sourceWindow])
                    }
                }
                guard let effectiveID, ids.contains(effectiveID), let workspace = item.workspace else { continue }
                let entry = entries[effectiveID]
                snapshot.rows.append(Observation(
                    window: window, workspaceID: workspace.id, workspaceName: workspace.name,
                    sessionID: effectiveID, tab: tab, stashedTabID: carrier.stashedTabID,
                    entry: entry,
                    hasCurrentMetadataOwner: phase2.validOwnerByWindow[windowKey] == true && (item.sessionListCacheReady || entry != nil)
                ))
            }
        }
        for (tabID, claims) in identitiesByTabID where claims.count > 1 {
            let affected = claims.intersection(ids)
            snapshot.contradictoryCarrierSessionIDs.formUnion(affected)
            snapshot.ambiguousSessionIDs.formUnion(affected)
            for id in affected {
                snapshot.bindingClaimDescriptions[id, default: []].formUnion(claimDescriptionsByTabID[tabID] ?? [])
            }
        }
        for (id, addresses) in phase2.liveAddresses {
            let keys = physicalKeys[id] ?? []
            let hasUnmatchedAddress = !keys.isEmpty && addresses.contains { address in
                !keys.contains { key in
                    key.workspaceID == address.workspaceID && key.tabID == address.tabID
                }
            }
            if addresses.count > 1 || hasUnmatchedAddress {
                snapshot.contradictoryCarrierSessionIDs.insert(id)
                snapshot.ambiguousSessionIDs.insert(id)
            }
        }
        for (id, observations) in snapshot.metadata {
            guard let first = observations.first else { continue }
            let placement = Placement(first)
            let hasMetadataConflict = observations.contains { Placement($0) != placement }
            let hasCarrierConflict = snapshot.claimedWorkspaceIDs[id]?.contains { $0 != placement.workspaceID } == true
            if hasMetadataConflict || hasCarrierConflict {
                snapshot.placementConflictSessionIDs.insert(id)
                snapshot.ambiguousSessionIDs.insert(id)
            }
        }
        for row in snapshot.rows where !snapshot.ambiguousSessionIDs.contains(row.sessionID) {
            if snapshot.uniqueLocations[row.sessionID] == nil {
                snapshot.uniqueLocations[row.sessionID] = row
            } else {
                snapshot.replicatedSessionIDs.insert(row.sessionID)
            }
        }
        return snapshot
    }

    private static func runtimeOwners(
        in snapshot: inout Snapshot,
        sessionIDs: Set<UUID>,
        scopesByWindow: [ObjectIdentifier: AgentSessionRuntimeStore.Scope]
    ) -> [UUID: RuntimeOwner] {
        var owners: [UUID: RuntimeOwner] = [:]
        for id in sessionIDs {
            let writer: AgentSessionRuntimeStore.Writer
            switch AgentSessionRuntimeStore.shared.resolveWriter(sessionID: id) {
            case let .unique(resolved): writer = resolved
            case .unavailable(.absent): continue
            case let .unavailable(reason):
                snapshot.runtimeWriterRejections[id] = .unavailable(reason)
                continue
            case .conflicting:
                snapshot.runtimeWriterRejections[id] = .conflicting
                continue
            }
            guard snapshot.affectedWorkspaceIDs(for: id).allSatisfy({ $0 == writer.identity.workspaceID }) else {
                snapshot.runtimeWriterRejections[id] = .conflicting
                continue
            }
            guard !snapshot.ambiguousSessionIDs.contains(id), writer.session.permitsBoundOperationAndSave,
                  let row = snapshot.rows.first(where: {
                      $0.sessionID == id && $0.workspaceID == writer.identity.workspaceID
                          && $0.tab.id == writer.session.tabID && $0.stashedTabID == nil
                          && scopesByWindow[ObjectIdentifier($0.window)]?.sessions[$0.tab.id] === writer.session
                          && $0.hasCurrentMetadataOwner && $0.entry?.id == id
                  }) else { continue }
            // Presentation is attached after runtime selection, never used to break a tie.
            owners[id] = RuntimeOwner(location: row, writer: writer)
        }
        return owners
    }
}
