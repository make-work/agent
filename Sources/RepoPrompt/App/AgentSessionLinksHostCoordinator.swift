import AppKit
import Combine
import Foundation
import os
import RepoPromptAgentProviderContracts
import RepoPromptAgentRuntime
import RepoPromptDomainRuntime
import RepoPromptShared

/// Pure value projection of delegation placement metadata pushed from the runtime coordinator
/// to `@MainActor` `WindowStatesManager` session indexes.
struct AgentSessionDelegationPlacementProjection: Equatable {
    let sessionID: UUID
    let workspaceID: UUID
    let tabID: UUID
    let organizationalParentID: UUID?
    let delegationScopeID: UUID?
}

private struct AgentSessionLaneBindingLocation: Hashable {
    let workspaceID: UUID
    let tabID: UUID
}

/// Pure lock-backed binding census over `MCPRoutingInventory.Snapshot`, callable from both
/// `@MainActor` `WindowStatesManager` and `@AgentSessionActor` `AgentSessionLinksHostCoordinator`.
struct AgentSessionLaneBindingCensus {
    #if DEBUG
        private struct ObserverBox: @unchecked Sendable {
            var handler: ((Set<UUID>, Int) -> Void)?
        }

        private static let observerLock = OSAllocatedUnfairLock(initialState: ObserverBox())

        static func setObserver(_ observer: ((Set<UUID>, Int) -> Void)?) {
            observerLock.withLock { $0.handler = observer }
        }
    #endif

    private var locations: Set<AgentSessionLaneBindingLocation> = []
    private var projectionOwners: [AgentSessionLaneBindingLocation: Set<Int>] = [:]
    private var activeOwners: [AgentSessionLaneBindingLocation: Set<Int>] = [:]
    private var ephemeralLocations: Set<AgentSessionLaneBindingLocation> = []
    private var duplicateWithinWindow = false

    fileprivate mutating func record(
        location: AgentSessionLaneBindingLocation, windowID: Int, duplicate: Bool, ephemeral: Bool, active: Bool
    ) {
        duplicateWithinWindow = duplicateWithinWindow || duplicate
        locations.insert(location)
        projectionOwners[location, default: []].insert(windowID)
        if ephemeral { ephemeralLocations.insert(location) }
        if active { activeOwners[location, default: []].insert(windowID) }
    }

    var count: Int {
        // Inactive durable projections reload from disk; ephemeral projections cannot.
        // Distinct locations, multiple active owners and duplicate rows fail closed.
        let total = locations.reduce(0) { count, location in
            let owners = ephemeralLocations.contains(location)
                ? projectionOwners[location]?.count ?? 0
                : activeOwners[location]?.count ?? 0
            return count + max(owners, 1)
        }
        return duplicateWithinWindow ? max(total, 2) : total
    }

    /// Counts every requested session in one physical-window walk over the routing inventory
    /// snapshot. Closed windows and terminating apps return no bindings.
    static func bindingCounts(
        in snapshot: MCPRoutingInventory.Snapshot,
        sessionIDs: Set<UUID>
    ) -> (counts: [UUID: Int], tabVisits: Int) {
        guard !snapshot.isTerminating, !sessionIDs.isEmpty else { return ([:], 0) }
        var bindings: [UUID: AgentSessionLaneBindingCensus] = [:]
        var tabVisits = 0
        for window in snapshot.windows where !window.isClosing {
            var seenInWindow: [UUID: Set<AgentSessionLaneBindingLocation>] = [:]
            for workspace in window.workspaces {
                for tab in workspace.composeTabs {
                    tabVisits += 1
                    guard let sessionID = tab.activeAgentSessionID, sessionIDs.contains(sessionID) else { continue }
                    let location = AgentSessionLaneBindingLocation(workspaceID: workspace.id, tabID: tab.id)
                    let duplicate = !seenInWindow[sessionID, default: []].insert(location).inserted
                    bindings[sessionID, default: AgentSessionLaneBindingCensus()].record(
                        location: location,
                        windowID: window.windowID,
                        duplicate: duplicate,
                        ephemeral: workspace.isEphemeral,
                        active: window.workspaceID == workspace.id
                    )
                }
            }
        }
        #if DEBUG
            let observer = observerLock.withLock { $0.handler }
            observer?(sessionIDs, tabVisits)
        #endif
        return (bindings.mapValues(\.count), tabVisits)
    }
}

/// Lock-backed snapshot of `@MainActor` window/presentation state pushed by `WindowStatesManager`
/// so `AgentSessionLinksHostCoordinator` can answer synchronous launch/host queries without
/// crossing onto `@MainActor`.
struct AgentSessionLinksHostWindowSnapshot {
    struct WeakSheetWindow {
        weak var window: NSWindow?
    }

    #if DEBUG
        struct WeakDebugWindowRuntime {
            weak var runtimeHost: AgentSessionRuntimeHost?
            let admittableLifecycleSaveWorkspaceIDs: Set<UUID>
        }
    #endif

    var restoreTopologyState: AgentSessionOversightRestoreTopologyState = .pending
    var discoveryStates: [AgentSessionLinkDiscoveryState] = []
    var modelAvailabilityByWindowID: [Int: AgentModelCatalog.AvailabilityContext] = [:]
    var modelAvailabilityProvidersByWindowID: [Int: @Sendable () -> AgentModelCatalog.AvailabilityContext] = [:]
    var localCreatorLabelsByWindowID: [Int: [UUID: String]] = [:]
    var sheetWindowsByWindowID: [Int: WeakSheetWindow] = [:]
    var hasBeenPushed = false
    #if DEBUG
        var debugWindowRuntimesByWindowID: [Int: WeakDebugWindowRuntime] = [:]
    #endif
}

/// Process-wide runtime host coordinator for oversight links, prepared saved runtimes, and lane
/// lifecycle.
///
/// Annotated `@MainActor` today and structured to flip cleanly to `@AgentSessionActor` in W4
/// alongside `RepoPromptAgentRuntime`, `AgentMode/Runtime`, and `AgentMode/Services`.
///
/// Isolation invariants:
/// - Owns `AgentSessionLinkEndpointHost` and `PreparedAgentSessionRuntimeRegistry` conformances so
///   `@MainActor` `WindowStatesManager` never directly conforms to `@AgentSessionActor` protocols.
/// - Reads window/app state via lock-backed `MCPRoutingInventory`, `AgentSessionLinksHostWindowSnapshot`,
///   and `PreparedVisitState`, or via `await MainActor.run` / `Task { @MainActor in ... }` passing
///   only value data (never `AgentTabSession`).
@AgentSessionActor
final class AgentSessionLinksHostCoordinator: AgentSessionLinkEndpointHost, PreparedAgentSessionRuntimeRegistry {
    static let agentHostRecoveryWarningPrefix = "agent-host-recovery:"
    typealias SavedOversightPreparationFailure = AgentSavedSessionTargetLoader.Failure

    private struct RegistryEntry {
        weak var manager: WindowStatesManager?
        let coordinator: AgentSessionLinksHostCoordinator
    }

    private struct PreparedVisitState {
        var coordinatorPreparationInFlight: [UUID: Int] = [:]
        var managerPreparationInFlight: [UUID: Int] = [:]
        var uiVisits: Set<UUID> = []
        var deferredVisitTickets: [UUID: UUID] = [:]
        var preparedRuntimeSessionIDs: Set<UUID> = []
        var oversightMetadataWorkspaceIDs: Set<UUID> = []
    }

    private struct IndependentCandidateCache {
        var withLocation: [AgentSessionLinkEndpointCandidate] = []
        var withoutLocation: [AgentSessionLinkEndpointCandidate] = []
    }

    private final class WeakCensusStore {
        weak var value: AgentSessionLinkCensusStore?

        init(_ value: AgentSessionLinkCensusStore) {
            self.value = value
        }
    }

    private nonisolated static let registry = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: RegistryEntry]())
    private nonisolated static let sharedCoordinatorLock = OSAllocatedUnfairLock<AgentSessionLinksHostCoordinator?>(initialState: nil)
    private nonisolated static let sharedIndependentCandidateCache = OSAllocatedUnfairLock(uncheckedState: IndependentCandidateCache())

    nonisolated static var currentShared: AgentSessionLinksHostCoordinator? {
        sharedCoordinatorLock.withLock { $0 }
    }

    static func resolveSharedCoordinator() async -> AgentSessionLinksHostCoordinator {
        if let existing = currentShared { return existing }
        return await MainActor.run { WindowStatesManager.shared.agentSessionLinksHost }
    }

    weak var windowStatesManager: WindowStatesManager?
    let agentRuntimeStore: AgentSessionRuntimeStore
    let routingInventory: MCPRoutingInventory
    let workspaceActivityCoordinator: WorkspaceActivityCoordinator

    private nonisolated let visitState = OSAllocatedUnfairLock(initialState: PreparedVisitState())
    nonisolated let windowSnapshot = OSAllocatedUnfairLock(uncheckedState: AgentSessionLinksHostWindowSnapshot())
    private nonisolated let independentCandidateCache = OSAllocatedUnfairLock(uncheckedState: IndependentCandidateCache())

    private var linkCensusesByWorkspaceID: [UUID: WeakCensusStore] = [:]
    private var preparedOversightCleanupTask: Task<Void, Never>?
    private var preparedOversightCleanupDirty = false
    private var preparedOversightConsentPairs: [UUID: Set<AgentSessionOversightIntent>] = [:]
    private var preparedOversightRunObservations: [UUID: AgentSessionLinkObservationToken] = [:]
    private var preparedOversightPendingVisits: [UUID: @AgentSessionActor () async -> Void] = [:]
    var topologyRefreshInFlight = false

    nonisolated init(
        windowStatesManager: WindowStatesManager?,
        agentRuntimeStore: AgentSessionRuntimeStore,
        routingInventory: MCPRoutingInventory,
        workspaceActivityCoordinator: WorkspaceActivityCoordinator
    ) {
        self.windowStatesManager = windowStatesManager
        self.agentRuntimeStore = agentRuntimeStore
        self.routingInventory = routingInventory
        self.workspaceActivityCoordinator = workspaceActivityCoordinator
    }

    /// Returns the 1-to-1 coordinator strongly retained for the lifetime of `manager`.
    nonisolated static func coordinator(
        for manager: WindowStatesManager,
        agentRuntimeStore: AgentSessionRuntimeStore,
        routingInventory: MCPRoutingInventory,
        workspaceActivityCoordinator: WorkspaceActivityCoordinator,
        isSharedManager: Bool = false
    ) -> AgentSessionLinksHostCoordinator {
        let key = ObjectIdentifier(manager)
        let resolved: AgentSessionLinksHostCoordinator = registry.withLock { table in
            if let existing = table[key], existing.manager === manager {
                return existing.coordinator
            }
            table = table.filter { $0.value.manager != nil }
            let created = AgentSessionLinksHostCoordinator(
                windowStatesManager: manager,
                agentRuntimeStore: agentRuntimeStore,
                routingInventory: routingInventory,
                workspaceActivityCoordinator: workspaceActivityCoordinator
            )
            table[key] = RegistryEntry(manager: manager, coordinator: created)
            return created
        }
        if isSharedManager {
            sharedCoordinatorLock.withLock { $0 = resolved }
        }
        return resolved
    }

    var preparedSessionRuntimes: (any PreparedAgentSessionRuntimeRegistry)? {
        self
    }

    nonisolated var isTerminating: Bool {
        routingInventory.snapshot.isTerminating
    }

    // MARK: - Lock-backed MainActor <-> Runtime snapshots

    nonisolated func updateWindowSnapshot(_ snapshot: AgentSessionLinksHostWindowSnapshot) {
        windowSnapshot.withLockUnchecked { $0 = snapshot }
    }

    nonisolated func cachedIndependentCandidates(includeLocation: Bool) -> [AgentSessionLinkEndpointCandidate] {
        if agentRuntimeStore === AgentSessionRuntimeStore.shared {
            return Self.sharedIndependentCandidateCache.withLockUnchecked { cache in
                includeLocation ? cache.withLocation : cache.withoutLocation
            }
        }
        return independentCandidateCache.withLockUnchecked { cache in
            includeLocation ? cache.withLocation : cache.withoutLocation
        }
    }

    static func refreshSharedIndependentCandidateCache(store: AgentSessionRuntimeStore) {
        if let coordinator = currentShared, coordinator.agentRuntimeStore === store {
            coordinator.refreshRuntimeHints()
            return
        }
        let withLocation = store.retainedExecutionHosts.flatMap { host -> [AgentSessionLinkEndpointCandidate] in
            guard host.isCanonicalIndependentHost, !host.route.isClosing, !host.scope.isRetiring,
                  let runtime = host.scope.linkExecution else { return [] }
            return host.scope.sessions.values.compactMap { session in
                guard let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                      endpoint.windowID == host.routeID else { return nil }
                return runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: true)
            }
        }
        let withoutLocation = withLocation.map { candidate in
            var stripped = candidate
            stripped.locationLabel = nil
            return stripped
        }
        sharedIndependentCandidateCache.withLockUnchecked { cache in
            cache.withLocation = withLocation
            cache.withoutLocation = withoutLocation
        }
    }

    nonisolated var oversightMetadataWorkspaceIDsSnapshot: Set<UUID> {
        let recorded = visitState.withLock(\.oversightMetadataWorkspaceIDs)
        let background = Set(agentRuntimeStore.backgroundProjectHostSnapshots().map(\.workspaceID))
        return recorded.union(background)
    }

    nonisolated func hasPreparedRuntimeHint(_ sessionID: UUID) -> Bool {
        visitState.withLock { $0.preparedRuntimeSessionIDs.contains(sessionID) }
    }

    nonisolated func recordManagerPreparedOversightPreparationBegin(_ id: UUID) {
        visitState.withLock { $0.managerPreparationInFlight[id, default: 0] += 1 }
    }

    /// Returns `true` when the manager-side hold count reached zero.
    nonisolated func recordManagerPreparedOversightPreparationEnd(_ id: UUID) -> Bool {
        visitState.withLock { state in
            let count = state.managerPreparationInFlight[id, default: 0]
            if count <= 1 {
                state.managerPreparationInFlight.removeValue(forKey: id)
                return true
            }
            state.managerPreparationInFlight[id] = count - 1
            return false
        }
    }

    nonisolated func recordPreparedRuntimeVisitClaim(_ sessionID: UUID) -> Bool {
        visitState.withLock { $0.uiVisits.insert(sessionID).inserted }
    }

    nonisolated func recordPreparedRuntimeVisitFinish(_ sessionID: UUID) {
        visitState.withLock { _ = $0.uiVisits.remove(sessionID) }
    }

    nonisolated func recordRuntimeVisitIntentBegin(_ sessionID: UUID) -> UUID? {
        guard !isTerminating else { return nil }
        return visitState.withLock { state in
            guard !state.uiVisits.contains(sessionID) else { return nil }
            let ticket = UUID()
            state.deferredVisitTickets[sessionID] = ticket
            return ticket
        }
    }

    nonisolated func isRuntimeVisitIntentCurrentNonisolated(_ sessionID: UUID, intent: UUID?) -> Bool {
        guard let intent, !isTerminating else { return false }
        return visitState.withLock { $0.deferredVisitTickets[sessionID] == intent }
    }

    nonisolated func clearRuntimeVisitStateForShutdown() {
        visitState.withLock { state in
            state.coordinatorPreparationInFlight.removeAll()
            state.managerPreparationInFlight.removeAll()
            state.uiVisits.removeAll()
            state.deferredVisitTickets.removeAll()
            state.preparedRuntimeSessionIDs.removeAll()
            state.oversightMetadataWorkspaceIDs.removeAll()
        }
    }

    private func refreshRuntimeHints() {
        let retainedHosts = agentRuntimeStore.retainedExecutionHosts
        let preparedIDs = Set(retainedHosts.compactMap { $0.workspaceActivation?.retainedCarrierSessionID })
            .union(agentRuntimeStore.retainedDrains.compactMap { $0.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID })
        let metadataWorkspaceIDs = Set(retainedHosts.compactMap { host in
            host.workspaceActivation.flatMap { $0.isCurrent ? $0.key.owner.workspaceID : nil }
        })
        visitState.withLock { state in
            state.preparedRuntimeSessionIDs = preparedIDs
            state.oversightMetadataWorkspaceIDs = metadataWorkspaceIDs
        }
        _ = independentLinkCandidates(includeLocation: true)
    }

    private func refreshIndependentCandidateCache(
        withLocation: [AgentSessionLinkEndpointCandidate]? = nil,
        withoutLocation: [AgentSessionLinkEndpointCandidate]? = nil
    ) {
        let without = withoutLocation ?? withLocation?.map { candidate in
            var stripped = candidate
            stripped.locationLabel = nil
            return stripped
        }
        independentCandidateCache.withLockUnchecked { cache in
            if let withLocation { cache.withLocation = withLocation }
            if let without { cache.withoutLocation = without }
        }
        if agentRuntimeStore === AgentSessionRuntimeStore.shared {
            Self.sharedIndependentCandidateCache.withLockUnchecked { cache in
                if let withLocation { cache.withLocation = withLocation }
                if let without { cache.withoutLocation = without }
            }
        }
    }

    private func notifyTopologyMayHaveChanged() {
        guard !isTerminating else { return }
        _ = independentLinkCandidates(includeLocation: true)
        Task {
            await AgentSessionLinkRuntimeBridge.shared.noteTopologyMayHaveChanged()
        }
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.syncAgentSessionLinksHostTopologySnapshot()
            windowStatesManager?.shadowCompareSessionLinkPlacements()
        }
    }

    // MARK: - Drain recovery & prepared saved runtimes

    func reportRetainedAgentHostDrain(_ drain: AgentSessionHostDrainRuntime) {
        guard case .retained? = drain.outcome else { return }
        let warningID = Self.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
        Task {
            await AgentSessionLinkRuntimeBridge.shared.reportPersistenceWarning(
                id: warningID,
                message: "A background Agent session could not finish saving or releasing its resources. Its original owner is retained. Retry settlement after correcting any storage problems.",
                canRetrySessionSettlement: true
            )
        }
    }

    /// Connect presentation to the original producer. This never starts or retries a drain.
    func observeAgentHostDrainRecovery(_ drain: AgentSessionHostDrainRuntime) {
        let warningID = Self.agentHostRecoveryWarningPrefix + drain.recoveryID.uuidString
        drain.observeRecovery { [weak self, weak drain] outcome in
            switch outcome {
            case .released:
                self?.refreshRuntimeHints()
                Task {
                    await AgentSessionLinkRuntimeBridge.shared.dismissPersistenceWarnings(ids: [warningID])
                }
            case .retained:
                self?.refreshRuntimeHints()
                if let drain {
                    self?.reportRetainedAgentHostDrain(drain)
                    if let id = drain.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID,
                       AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: id)
                    {
                        self?.schedulePreparedOversightCleanup()
                    }
                }
            case .cancelled, .timedOut:
                break
            }
        }
    }

    /// The warning names an exact drain, not a reusable session ID. Reading or visiting it
    /// never retries the save; only the explicit action below joins the retained producer.
    func retryRetainedAgentHostDrain(warningID: String) async {
        let prefix = Self.agentHostRecoveryWarningPrefix
        guard !isTerminating, warningID.hasPrefix(prefix),
              let recoveryID = UUID(uuidString: String(warningID.dropFirst(prefix.count))),
              let drain = (agentRuntimeStore.retainedDrains + agentRuntimeStore.retainedSessionRemovalDrains).first(where: { $0.recoveryID == recoveryID }),
              case .retained? = drain.outcome else { return }
        observeAgentHostDrainRecovery(drain)
        drain.attemptRecovery()
        _ = await drain.wait(until: .now.advanced(by: .seconds(5)))
        refreshRuntimeHints()
    }

    func hasPreparedRuntime(_ sessionID: UUID) -> Bool {
        let present = canonicalRetainedHost(sessionID) != nil || agentRuntimeStore.hasRetiringWriter(sessionID: sessionID)
        visitState.withLock { state in
            if present {
                state.preparedRuntimeSessionIDs.insert(sessionID)
            } else {
                state.preparedRuntimeSessionIDs.remove(sessionID)
            }
        }
        return present
    }

    func claimPreparedRuntimeVisit(_ sessionID: UUID) -> Bool {
        let inserted = recordPreparedRuntimeVisitClaim(sessionID)
        if inserted {
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.preparedOversightUIVisits.insert(sessionID)
            }
        }
        return inserted
    }

    func finishPreparedRuntimeVisit(_ sessionID: UUID) {
        recordPreparedRuntimeVisitFinish(sessionID)
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.preparedOversightUIVisits.remove(sessionID)
        }
        notifyTopologyMayHaveChanged()
    }

    /// Latest guarded UI intent wins. These closures schedule activation, not waiter completion;
    /// a newer explicit visit supersedes an older queued one without running both.
    func beginRuntimeVisitIntent(_ sessionID: UUID) -> UUID? {
        guard let ticket = recordRuntimeVisitIntentBegin(sessionID) else { return nil }
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.canonicalDeferredVisitTickets[sessionID] = ticket
        }
        return ticket
    }

    func isRuntimeVisitIntentCurrent(_ sessionID: UUID, intent: UUID?) -> Bool {
        isRuntimeVisitIntentCurrentNonisolated(sessionID, intent: intent)
    }

    func queuePreparedRuntimeVisit(_ sessionID: UUID, resume: @escaping @AgentSessionActor () async -> Void) {
        queuePreparedRuntimeVisit(sessionID, intent: beginRuntimeVisitIntent(sessionID), resume: resume)
    }

    /// Bridge entry called from `@MainActor` `WindowStatesManager.queuePreparedRuntimeVisit`.
    /// Note: `resume` intentionally stays `@MainActor` after W4 flips this class to `@AgentSessionActor`.
    func queuePreparedRuntimeVisitFromMain(
        _ sessionID: UUID,
        intent: UUID?,
        resume: @escaping @MainActor () async -> Void
    ) {
        queuePreparedRuntimeVisit(sessionID, intent: intent) {
            await resume()
        }
    }

    func queuePreparedRuntimeVisit(_ sessionID: UUID, intent: UUID?, resume: @escaping @AgentSessionActor () async -> Void) {
        guard let ticket = intent, isRuntimeVisitIntentCurrent(sessionID, intent: ticket) else { return }
        let drains = agentRuntimeStore.retainedDrains.filter {
            !$0.scope.liveSessionTabIDs(for: sessionID).isEmpty
        }
        if drains.count == 1, let drain = drains.first {
            observeAgentHostDrainRecovery(drain)
            preparedOversightPendingVisits.removeValue(forKey: sessionID)
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.preparedOversightPendingVisits.removeValue(forKey: sessionID)
            }
            drain.deferVisit(presenterID: sessionID, isDestinationCurrent: { [weak self] in
                self?.isRuntimeVisitIntentCurrent(sessionID, intent: ticket) == true
            }) { [weak self] in
                guard let self else { return }
                let deliver: @AgentSessionActor () async -> Void = { [weak self] in
                    guard self?.isRuntimeVisitIntentCurrent(sessionID, intent: ticket) == true else { return }
                    // The visit itself revalidates its presenter and workspace before admission.
                    await resume()
                }
                #if DEBUG
                    let manager = windowStatesManager
                    Task { @MainActor [weak self, weak manager] in
                        if let schedule = manager?.test_scheduleCanonicalVisitResume {
                            schedule {
                                await self?.runDeferredVisit(deliver)
                            }
                            return
                        }
                        await self?.runDeferredVisit(deliver)
                    }
                    return
                #else
                    Task { await deliver() }
                #endif
            }
            return
        }
        if !hasPreparedRuntime(sessionID) {
            Task { [weak self] in
                guard self?.isRuntimeVisitIntentCurrent(sessionID, intent: ticket) == true else { return }
                await resume()
            }
            return
        }
        preparedOversightPendingVisits[sessionID] = { [weak self] in
            guard self?.isRuntimeVisitIntentCurrent(sessionID, intent: ticket) == true else { return }
            await resume()
        }
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.preparedOversightPendingVisits[sessionID] = {}
        }
        schedulePreparedOversightCleanup()
    }

    #if DEBUG
        private func runDeferredVisit(_ deliver: @escaping @AgentSessionActor () async -> Void) async {
            await deliver()
        }
    #endif

    func prepareScopedSavedTarget(_ sessionID: UUID, isStillAuthorized: @escaping @AgentSessionActor () -> Bool) async -> Bool {
        if case .success = await prepareSavedOversightTarget(sessionID, isStillAuthorized: isStillAuthorized) { return true }
        return false
    }

    /// Extract agreeing placement metadata on the runtime actor and push a plain value to `@MainActor`.
    func projectDelegationPlacement(_ writer: AgentSessionRuntimeStore.Writer) {
        guard writer.isCurrent else { return }
        let projection = AgentSessionDelegationPlacementProjection(
            sessionID: writer.identity.sessionID,
            workspaceID: writer.identity.workspaceID,
            tabID: writer.session.tabID,
            organizationalParentID: writer.session.organizationalParentID,
            delegationScopeID: writer.session.delegationScopeID
        )
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.applyDelegationPlacementProjection(projection)
        }
    }

    func beginPreparedOversightPreparation(_ id: UUID) {
        visitState.withLock { $0.coordinatorPreparationInFlight[id, default: 0] += 1 }
        Task { @MainActor [weak windowStatesManager] in
            windowStatesManager?.preparedOversightPreparationInFlight[id, default: 0] += 1
        }
    }

    func endPreparedOversightPreparation(_ id: UUID) {
        let reachedZero = visitState.withLock { state -> Bool in
            let count = state.coordinatorPreparationInFlight[id, default: 0]
            if count <= 1 {
                state.coordinatorPreparationInFlight.removeValue(forKey: id)
                return true
            }
            state.coordinatorPreparationInFlight[id] = count - 1
            return false
        }
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager else { return }
            let count = manager.preparedOversightPreparationInFlight[id, default: 0]
            if count <= 1 {
                manager.preparedOversightPreparationInFlight.removeValue(forKey: id)
            } else {
                manager.preparedOversightPreparationInFlight[id] = count - 1
            }
        }
        if reachedZero {
            notifyPreparedOversightPreparationEnded(id)
        }
    }

    func notifyPreparedOversightPreparationEnded(_ id: UUID) {
        // An otherwise settled reader may have been waiting for this last preparation.
        canonicalRetainedHost(id)?.scope.presentation.notifyTranscriptReaders()
        schedulePreparedOversightCleanup()
    }

    /// Approval preflight is a point read only. It never composes a host or creates a claim.
    func checkSavedOversightTarget(_ sessionID: UUID) async -> SavedOversightPreparationFailure? {
        guard !isTerminating, !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: sessionID) else { return .missing }
        switch agentRuntimeStore.resolveWriter(sessionID: sessionID) {
        case let .unique(writer):
            if (try? writer.admitCommand().get()) != nil { return nil }
            if let interrupted = AgentSavedSessionTargetLoader.interruptedFailure(for: writer.session) {
                return interrupted
            }
            guard AgentSavedSessionTargetLoader.canHydrateOriginalColdWriter(writer) else { return .changed }
        case .conflicting: return .ambiguous
        case .unavailable(.absent): break
        case .unavailable: return .changed
        }
        do {
            _ = try await AppSavedAgentSessionExecution.resolve(sessionID, domain: AppDomainRuntimeComposition.shared.runtime) { [self] in
                !isTerminating && !Task.isCancelled
            }
            return nil
        } catch let failure as SavedOversightPreparationFailure {
            return failure
        } catch {
            return .unreadable
        }
    }

    func prepareSavedOversightTarget(
        _ target: UUID,
        providerEnvironment: AppSavedAgentSessionExecution.ProviderEnvironment? = nil,
        workspaceID: UUID? = nil,
        allowsParent: @AgentSessionActor (UUID?) -> Bool = { _ in true },
        isStillAuthorized: @escaping @AgentSessionActor () -> Bool
    ) async -> Result<AgentSessionRuntimeStore.Writer, SavedOversightPreparationFailure> {
        let authorized: @AgentSessionActor () -> Bool = { [self] in
            !Task.isCancelled && !isTerminating && isStillAuthorized()
                && !visitState.withLock { $0.uiVisits.contains(target) }
                && !AgentSessionDeletionRegistry.shared.blocksNewOversight(sessionID: target)
        }
        guard authorized() else { return .failure(.changed) }
        let originalColdWriter: AgentSessionRuntimeStore.Writer?
        switch agentRuntimeStore.resolveWriter(sessionID: target) {
        case let .unique(writer):
            guard workspaceID == nil || writer.identity.workspaceID == workspaceID,
                  let host = writer.scope.executableHost, !host.route.isClosing, writer.scope.linkExecution != nil
            else { return .failure(.changed) }
            #if DEBUG
                guard !host.isCanonicalIndependentHost || host.workspaceActivation?.isCurrent == true else { return .failure(.changed) }
            #else
                guard host.isCanonicalIndependentHost, host.workspaceActivation?.isCurrent == true else { return .failure(.changed) }
            #endif
            guard allowsParent(writer.session.parentSessionID) else { return .failure(.missing) }
            if (try? writer.admitCommand().get()) != nil { return .success(writer) }
            if let interrupted = AgentSavedSessionTargetLoader.interruptedFailure(for: writer.session) {
                return .failure(interrupted)
            }
            guard AgentSavedSessionTargetLoader.canHydrateOriginalColdWriter(writer) else { return .failure(.changed) }
            originalColdWriter = writer
        case .conflicting: return .failure(.ambiguous)
        case .unavailable(.absent): originalColdWriter = nil
        case .unavailable: return .failure(.changed)
        }
        let domain = AppDomainRuntimeComposition.shared.runtime
        do {
            let lookup = try await AppSavedAgentSessionExecution.resolve(target, domain: domain, workspaceID: workspaceID, isStillAuthorized: authorized)
            guard allowsParent(lookup.target.entry.parentSessionID) else { return .failure(.missing) }
            if let originalColdWriter {
                let loaded = try await AppSavedAgentSessionExecution.hydrateOriginal(originalColdWriter, lookup: lookup, isStillAuthorized: authorized)
                guard authorized(), loaded.writer.isCurrent else { return .failure(.changed) }
                if let interrupted = AgentSavedSessionTargetLoader.interruptedFailure(for: loaded.writer.session) {
                    return .failure(interrupted)
                }
                guard (try? loaded.writer.admitCommand().get()) != nil else { return .failure(.changed) }
                refreshRuntimeHints()
                notifyTopologyMayHaveChanged()
                return .success(loaded.writer)
            }
            #if DEBUG
                let testOverrides: (
                    checkpoint: WorkspaceRootDirectoryProbe.Checkpoint?,
                    environment: AppSavedAgentSessionExecution.ProviderEnvironment?
                ) = await MainActor.run { [weak windowStatesManager] in
                    (
                        windowStatesManager?.test_savedHostRootProbeCheckpoint,
                        providerEnvironment ?? windowStatesManager?.test_savedHostProviderEnvironments[target]
                    )
                }
                let rootProbeCheckpoint = testOverrides.checkpoint
                let environment = testOverrides.environment
            #else
                let rootProbeCheckpoint: WorkspaceRootDirectoryProbe.Checkpoint? = nil
                let environment = providerEnvironment
            #endif
            let result = try await AppSavedAgentSessionExecution.compose(
                target: lookup.target, catalog: lookup.catalog, domain: domain,
                installRoute: { host in
                    let transport: MCPService = if let injected = environment?.mcpTransport {
                        injected
                    } else {
                        await MainActor.run { AppGlobalMCPServiceComposition.transport }
                    }
                    try await host.registerHostCatalog(service: transport)
                }, providerEnvironment: environment, rootProbeCheckpoint: rootProbeCheckpoint, isStillAuthorized: authorized
            )
            let writer = result.writer
            if result.source == .savedPayload, let runtime = writer.scope.linkExecution,
               let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: writer.session.tabID),
               let candidate = runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: false)
            {
                preparedOversightRunObservations[target] = agentSessionLinkInstallObservation(for: candidate) { [weak self] in
                    self?.schedulePreparedOversightCleanup()
                }
                refreshRuntimeHints()
                notifyTopologyMayHaveChanged()
                schedulePreparedOversightCleanup()
            }
            guard authorized(), (try? writer.admitCommand().get()) != nil else { return .failure(.changed) }
            refreshRuntimeHints()
            return .success(writer)
        } catch let failure as SavedOversightPreparationFailure {
            return .failure(failure)
        } catch let failure as AgentSavedSessionTargetLoader.RuntimeLoadFailure {
            if case let .lookup(reason) = failure.reason { return .failure(reason) }
            return .failure(.changed)
        } catch {
            return .failure(Task.isCancelled || !authorized() ? .changed : .unreadable)
        }
    }

    /// Observe the same saved-host lifetime after a child finishes its configured first write.
    /// This does not take ownership of presentation or release controls before their own expiry.
    func retainChildControl(_ command: AgentSessionRuntimeStore.Command, host: AgentSessionRuntimeHost) {
        let session = command.writer.session
        let id = command.identity.sessionID
        guard command.isCurrent, command.writer.scope === host.scope, canonicalRetainedHost(id) === host,
              let control = session.mcpControlContext, control.sessionID == id,
              let runtime = host.scope.linkExecution, let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
              let candidate = runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: false) else { return }
        host.retainControlRegistration(control.registration) { [weak self] in
            self?.schedulePreparedOversightCleanup()
        }
        if preparedOversightRunObservations[id] == nil {
            preparedOversightRunObservations[id] = agentSessionLinkInstallObservation(for: candidate) { [weak self] in
                self?.schedulePreparedOversightCleanup()
            }
        }
        refreshRuntimeHints()
        notifyTopologyMayHaveChanged()
        schedulePreparedOversightCleanup()
    }

    private func canonicalRetainedHost(_ sessionID: UUID) -> AgentSessionRuntimeHost? {
        canonicalRetainedWriter(sessionID)?.scope.executableHost
    }

    private func canonicalRetainedWriter(_ sessionID: UUID) -> AgentSessionRuntimeStore.Writer? {
        guard case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
              let host = writer.scope.executableHost, let activation = host.workspaceActivation,
              activation.retainedCarrierSessionID == sessionID else { return nil }
        // The creation transaction owns disposal until configured persistence admits a normal
        // command. An unconnected provisional tab is not an idle retained child.
        guard activation.savedCarrierSessionID == sessionID || (try? writer.admitCommand().get()) != nil else { return nil }
        return writer
    }

    func startSavedHostRetirement(
        _ host: AgentSessionRuntimeHost, sessionID: UUID, destructive: Bool, committedLaneArchive: Bool = false
    ) -> AgentSessionHostDrainRuntime {
        if let drain = host.scope.retainedDrain { return drain }
        let drain = destructive || committedLaneArchive ? host.beginCancellationRetirement() : host.beginRetirement()
        let routeID = host.routeID
        if let visit = preparedOversightPendingVisits.removeValue(forKey: sessionID), !destructive {
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.preparedOversightPendingVisits.removeValue(forKey: sessionID)
            }
            let ticket = visitState.withLock { $0.deferredVisitTickets[sessionID] }
            queuePreparedRuntimeVisit(sessionID, intent: ticket, resume: visit)
        } else {
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.preparedOversightPendingVisits.removeValue(forKey: sessionID)
            }
        }
        preparedOversightConsentPairs.removeValue(forKey: sessionID)
        preparedOversightRunObservations.removeValue(forKey: sessionID)?.invalidate()
        observeAgentHostDrainRecovery(drain)
        refreshRuntimeHints()
        Task {
            if !destructive {
                await AgentSessionLinkRuntimeBridge.shared.noteOversightWindowClosing(windowID: routeID)
            }
            await AgentSessionLinkRuntimeBridge.shared.invalidateWindow(routeID, reason: .windowClosed)
            drain.startIfNeeded()
        }
        return drain
    }

    /// A UI visit may take over an idle saved runtime, but never creates a second writer or
    /// cancels an accepted managed task. Active ownership is the ordinary binding-transition block.
    func releasePreparedOversightOwnerForVisit(sessionID: UUID, preparingReplacement: Bool = false) async -> Bool {
        guard !Task.isCancelled, !isTerminating else { return false }
        func writerReleased(in scope: AgentSessionRuntimeStore.Scope) -> Bool {
            guard !Task.isCancelled, !isTerminating,
                  case .unavailable(.absent) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
                  !agentRuntimeStore.hasRetiringWriter(sessionID: sessionID) else { return false }
            return scope.hasReleasedWriterClaims || scope.retainedDrain?.sessionOutcomes.values.contains {
                $0.sessionID == sessionID && $0.outcome == .released
            } == true
        }

        let drain: AgentSessionHostDrainRuntime
        if let writer = canonicalRetainedWriter(sessionID), let host = writer.scope.executableHost {
            let managerHeld = await MainActor.run { [weak windowStatesManager] in
                windowStatesManager?.preparedOversightPreparationInFlight[sessionID] != nil
            }
            guard !Task.isCancelled, !isTerminating, !preparingReplacement, !managerHeld,
                  visitState.withLock({ $0.coordinatorPreparationInFlight[sessionID] == nil }) else { return false }
            // Cleanup may have released this writer while we checked the window. Never retire its replacement.
            guard writer.isCurrent else { return writerReleased(in: writer.scope) }
            guard writer.scope.settlement(for: writer.session).canJoinHostDrain else { return false }
            drain = startSavedHostRetirement(host, sessionID: sessionID, destructive: false)
        } else if let retiring = agentRuntimeStore.retainedDrains.first(where: {
            $0.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID == sessionID
        }) {
            guard !preparingReplacement else { return false }
            drain = retiring
        } else {
            return !agentRuntimeStore.hasRetiringWriter(sessionID: sessionID)
        }
        // Releasing routes and workspace resources can outlast the writer's final save and release.
        if !drain.scope.hasReleasedWriterClaims {
            _ = await drain.wait(until: .now.advanced(by: .seconds(2)))
        }
        refreshRuntimeHints()
        return writerReleased(in: drain.scope)
    }

    /// Event-driven lifetime, not a polling timer or an independent link authority. The bridge's
    /// committed live links retain an owner; a saved intent alone does not keep a revoked run alive.
    func schedulePreparedOversightCleanup() {
        guard !isTerminating,
              agentRuntimeStore.retainedExecutionHosts.contains(where: { $0.workspaceActivation?.retainedCarrierSessionID != nil })
              || agentRuntimeStore.retainedDrains.contains(where: { $0.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID != nil })
        else { return }
        preparedOversightCleanupDirty = true
        guard preparedOversightCleanupTask == nil else { return }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await drainPreparedOversightCleanupLoop()
        }
        preparedOversightCleanupTask = task
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager, manager.preparedOversightCleanupTask == nil else { return }
            manager.preparedOversightCleanupTask = task
            await task.value
            if manager.preparedOversightCleanupTask == task {
                manager.preparedOversightCleanupTask = nil
            }
        }
    }

    func runPreparedOversightCleanup() async {
        schedulePreparedOversightCleanup()
        await preparedOversightCleanupTask?.value
    }

    private func drainPreparedOversightCleanupLoop() async {
        defer {
            preparedOversightCleanupTask = nil
            refreshRuntimeHints()
        }
        while preparedOversightCleanupDirty, !isTerminating, !Task.isCancelled {
            preparedOversightCleanupDirty = false
            // A durable tombstone is a new settlement fact, not a storage retry. It can
            // release an owner whose earlier drain met an in-progress deletion.
            for drain in agentRuntimeStore.retainedDrains {
                guard let id = drain.scope.executableHost?.workspaceActivation?.retainedCarrierSessionID,
                      AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: id) else { continue }
                preparedOversightPendingVisits.removeValue(forKey: id)
                visitState.withLock { _ = $0.deferredVisitTickets.removeValue(forKey: id) }
                Task { @MainActor [weak windowStatesManager] in
                    windowStatesManager?.preparedOversightPendingVisits.removeValue(forKey: id)
                    windowStatesManager?.canonicalDeferredVisitTickets.removeValue(forKey: id)
                }
                drain.settleAfterDurableDeletion(sessionID: id)
            }
            let managerSnapshot: (
                preparationInFlightIDs: Set<UUID>,
                consentPairs: [(target: UUID, observer: UUID, sourceScopeID: UUID?, isMessages: Bool)]
            ) = await MainActor.run { [weak windowStatesManager] in
                guard let manager = windowStatesManager else { return ([], []) }
                let pairs = manager.preparedOversightConsentPairs.flatMap { targetID, intents in
                    intents.map { intent in
                        (
                            target: targetID,
                            observer: intent.observerSessionID,
                            sourceScopeID: intent.sourceScopeID,
                            isMessages: intent.isMessages
                        )
                    }
                }
                return (Set(manager.preparedOversightPreparationInFlight.keys), pairs)
            }
            for pair in managerSnapshot.consentPairs {
                let intent = AgentSessionOversightIntent(
                    observerSessionID: pair.observer,
                    targetSessionID: pair.target,
                    sourceScopeID: pair.sourceScopeID,
                    level: pair.isMessages ? .messages : .manage
                )
                preparedOversightConsentPairs[pair.target, default: []].update(with: intent)
            }
            let inventory = await AgentSessionLinkRuntimeBridge.shared.oversightInventory(includeLocation: false)
            let consent = await AgentSessionLinkRuntimeBridge.shared.delegationScopes.linkConsent
            let retained = Set(inventory.live.filter { item in
                item.sourceScopeID.map {
                    consent.permits(scopeID: $0, observer: item.observerSessionID, target: item.targetSessionID, at: Date())
                } ?? true
            }.flatMap { [$0.observerSessionID, $0.targetSessionID] })
            for host in agentRuntimeStore.retainedExecutionHosts {
                guard let id = host.workspaceActivation?.retainedCarrierSessionID,
                      visitState.withLock({ $0.coordinatorPreparationInFlight[id] == nil }),
                      !managerSnapshot.preparationInFlightIDs.contains(id),
                      canonicalRetainedHost(id) === host, !host.scope.isRetiring,
                      let session = host.scope.sessions.values.first(where: { $0.activeAgentSessionID == id }) else { continue }
                let pairs = inventory.persisted.filter { $0.targetSessionID == id || $0.observerSessionID == id }
                for pair in pairs where pair.targetSessionID == id {
                    preparedOversightConsentPairs[id, default: []].update(with: pair)
                }
                let known = preparedOversightConsentPairs[id] ?? []
                let revoked = !known.isEmpty && known.allSatisfy { pair in
                    pair.sourceScopeID.map { !consent.permits(scopeID: $0, observer: pair.observerSessionID, target: id, at: Date()) } ?? false
                }
                let deleted = AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: id)
                let destructive = deleted || revoked
                let visitPending = preparedOversightPendingVisits[id] != nil
                let hasControlOwner = host.retainedControlRegistration.map {
                    $0 == session.mcpControlContext?.registration
                } ?? false
                let naturallyUnowned = !hasControlOwner && !retained.contains(id) && pairs.isEmpty
                if destructive || ((visitPending || naturallyUnowned) && host.scope.settlement(for: session).canJoinHostDrain) {
                    _ = startSavedHostRetirement(host, sessionID: id, destructive: destructive)
                }
            }
        }
    }

    // MARK: - Canonical metadata & candidates

    func independentLinkRuntime(
        for endpoint: DomainAgentSessionLinkEndpointIdentity
    ) -> AgentSessionLinkExecutionRuntime? {
        guard let runtime = agentSessionLinkCommandRuntime(for: endpoint),
              runtime.scope?.executableHost?.isCanonicalIndependentHost == true else { return nil }
        return runtime
    }

    var oversightMetadataWorkspaceIDs: Set<UUID> {
        let ids = Set(agentRuntimeStore.retainedExecutionHosts.compactMap { host in
            host.workspaceActivation.flatMap { $0.isCurrent ? $0.key.owner.workspaceID : nil }
        })
        visitState.withLock { $0.oversightMetadataWorkspaceIDs = ids }
        return ids
    }

    func publishCanonicalOversightMetadata(
        _ records: [DomainWorkspaceSnapshot],
        notifyOperatorPresence: Bool = true
    ) {
        guard !records.isEmpty, !isTerminating else { return }
        let byWorkspace = Dictionary(records.map { ($0.document.workspaceID, $0) }, uniquingKeysWith: { first, _ in first })
        var renamedEndpoints = Set<DomainAgentSessionLinkEndpointIdentity>()
        var changedLocationWorkspaces = Set<UUID>()
        for host in agentRuntimeStore.retainedExecutionHosts {
            guard let activation = host.workspaceActivation, activation.isCurrent,
                  let workspaceID = activation.key.owner.workspaceID, let record = byWorkspace[workspaceID],
                  let runtime = host.scope.linkExecution else { continue }
            let delta = activation.acceptOversightMetadata(record)
            for tabID in delta.tabs {
                if let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: tabID) {
                    renamedEndpoints.insert(endpoint)
                }
            }
            if delta.locationInputsChanged { changedLocationWorkspaces.insert(workspaceID) }
        }
        refreshRuntimeHints()
        if notifyOperatorPresence {
            let workspaceIDs = Set(byWorkspace.keys)
            Task { @MainActor [weak windowStatesManager] in
                windowStatesManager?.operatorPresenceIndex.committedTabsChanged(in: workspaceIDs)
            }
        }
        if !renamedEndpoints.isEmpty {
            let endpoints = renamedEndpoints
            Task {
                await AgentSessionLinkRuntimeBridge.shared.noteCanonicalOversightTitlesChanged(endpoints)
            }
        }
        for workspaceID in changedLocationWorkspaces {
            AgentSessionLinkLocationInvalidationSink.locationLabelsChanged(inWorkspace: workspaceID)
        }
    }

    private func independentLinkCandidate(sessionID: UUID, includeLocation: Bool) -> AgentSessionLinkEndpointCandidate? {
        guard case let .unique(writer) = agentRuntimeStore.resolveWriter(sessionID: sessionID),
              let runtime = writer.scope.linkExecution,
              let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: writer.session.tabID),
              independentLinkRuntime(for: endpoint) === runtime else { return nil }
        return runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: includeLocation)
    }

    private func independentLinkCandidates(includeLocation: Bool) -> [AgentSessionLinkEndpointCandidate] {
        let candidates = agentRuntimeStore.retainedExecutionHosts.flatMap { host -> [AgentSessionLinkEndpointCandidate] in
            guard host.isCanonicalIndependentHost, let runtime = host.scope.linkExecution else { return [] }
            return host.scope.sessions.values.compactMap { session in
                guard let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: session.tabID),
                      independentLinkRuntime(for: endpoint) === runtime else { return nil }
                return runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: includeLocation)
            }
        }
        if includeLocation {
            refreshIndependentCandidateCache(withLocation: candidates)
        } else {
            refreshIndependentCandidateCache(withoutLocation: candidates)
        }
        return candidates
    }

    #if DEBUG
        private func uniqueRoutingWindow(withID windowID: Int) -> MCPRoutingInventory.Window? {
            routingInventory.snapshot.agentWindow(withID: windowID)
        }

        private func debugRuntimeHost(
            forWindowID windowID: Int,
            fallbackTab: ComposeTabState? = nil,
            fallbackWorkspaceID: UUID? = nil
        ) -> AgentSessionRuntimeHost? {
            guard uniqueRoutingWindow(withID: windowID) != nil else { return nil }
            if let host = windowSnapshot.withLockUnchecked({ $0.debugWindowRuntimesByWindowID[windowID]?.runtimeHost }) {
                return host
            }
            guard let sessionID = fallbackTab?.activeAgentSessionID,
                  let workspaceID = fallbackWorkspaceID,
                  case let .unique(writer) = agentRuntimeStore.resolveWriter(
                      sessionID: sessionID, expectedWorkspaceID: workspaceID
                  ),
                  let host = writer.scope.executableHost,
                  host.routeID == windowID
            else { return nil }
            return host
        }

        func debugLinkRuntime(forWindowID windowID: Int) -> AgentSessionLinkExecutionRuntime? {
            debugRuntimeHost(forWindowID: windowID)?.scope.linkExecution
        }

        func debugOwningLinkRuntime(
            for endpoint: DomainAgentSessionLinkEndpointIdentity
        ) -> AgentSessionLinkExecutionRuntime? {
            guard !isTerminating,
                  let runtime = debugLinkRuntime(forWindowID: endpoint.windowID),
                  runtime.agentSessionLinkObserverEndpoint(tabID: endpoint.tabID) == endpoint
            else { return nil }
            return runtime
        }

        private func debugWindowCandidate(
            in window: MCPRoutingInventory.Window,
            tab: ComposeTabState,
            workspace: WorkspaceModel,
            host: AgentSessionRuntimeHost,
            runtime: AgentSessionLinkExecutionRuntime,
            includeLocation: Bool
        ) -> AgentSessionLinkEndpointCandidate? {
            guard let sessionID = tab.activeAgentSessionID,
                  let session = runtime.sessions[tab.id],
                  session.activeAgentSessionID == sessionID,
                  let endpoint = runtime.agentSessionLinkObserverEndpoint(tabID: tab.id),
                  endpoint.windowID == window.windowID,
                  endpoint.workspaceID == workspace.id,
                  endpoint.sessionID == sessionID
            else { return nil }
            if host.isCanonicalIndependentHost,
               session.persistentSessionBindingIdentity?.workspaceID == workspace.id
            {
                return nil
            }
            let locationLabel: String?
            if includeLocation {
                if let canonical = runtime.canonicalOversightLocationLabel(for: session) {
                    locationLabel = canonical
                } else {
                    let binding = AgentWorktreeRuntimeWorkspaceResolver.primaryExecutionBinding(
                        in: session.worktreeBindings,
                        fallbackWorkspacePath: workspace.repoPaths.first
                    )
                    locationLabel = AgentMonitorLocationLabelFormatter.label(
                        worktreeLabel: binding.map { AgentWorktreeLabelFormatter.label(for: $0.summary) },
                        workspaceName: workspace.name
                    )
                }
            } else {
                locationLabel = nil
            }
            return AgentSessionLinkEndpointCandidate(
                windowID: window.windowID,
                workspaceID: workspace.id,
                tabID: tab.id,
                sessionID: sessionID,
                persistentBindingGeneration: endpoint.persistentBindingGeneration,
                bindingTransitionGeneration: endpoint.bindingTransitionGeneration,
                isTopLevel: session.parentSessionID == nil,
                hasLoadedPersistedState: session.hasLoadedPersistedState,
                bindingTransitionInProgress: session.bindingTransitionInProgress,
                isClosing: window.isClosing
                    || AgentSessionDeletionRegistry.shared.isPermanentlyDeleted(sessionID: sessionID),
                isMCPControlled: session.mcpControlContext != nil,
                isMCPOriginated: session.isMCPOriginated,
                roleAllowsOutboundMonitoring: AgentSessionLinkToolPolicy.allowsOutboundMonitoring(
                    taskLabelKind: session.mcpControlContext?.taskLabelKind
                ),
                displayName: tab.name,
                providerDisplayName: session.selectedAgent.displayName,
                locationLabel: locationLabel,
                restorationReadiness: session.qualifiedRestorationReadiness,
                isDeletionInProgress: AgentSessionDeletionRegistry.shared.isDeletionInProgress(sessionID: sessionID),
                parentSessionID: session.parentSessionID,
                createdByOverseerSessionID: session.createdByOverseerSessionID
            )
        }
    #endif

    func agentSessionLinkCandidates(includeLocation: Bool) -> [AgentSessionLinkEndpointCandidate] {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled {
                AgentSessionLinkCatalogReadProbe.record(0)
                if includeLocation { AgentSessionLinkCatalogReadProbe.record(1) }
            }
        #endif
        guard !isTerminating else { return [] }
        #if DEBUG
            var candidates = independentLinkCandidates(includeLocation: includeLocation)
            let snapshot = routingInventory.snapshot
            let countsByWindowID = Dictionary(snapshot.windows.map { ($0.windowID, 1) }, uniquingKeysWith: +)
            for window in snapshot.windows where !window.isClosing && countsByWindowID[window.windowID] == 1 {
                guard let workspace = window.activeWorkspace else { continue }
                for tab in workspace.composeTabs {
                    guard let host = debugRuntimeHost(
                        forWindowID: window.windowID,
                        fallbackTab: tab,
                        fallbackWorkspaceID: workspace.id
                    ),
                        let runtime = host.scope.linkExecution
                    else { continue }
                    if let candidate = debugWindowCandidate(
                        in: window, tab: tab, workspace: workspace,
                        host: host, runtime: runtime, includeLocation: includeLocation
                    ) {
                        candidates.append(candidate)
                    }
                }
            }
            return candidates
        #else
            return independentLinkCandidates(includeLocation: includeLocation)
        #endif
    }

    func agentSessionLinkPublishCreatorNames(_ names: [UUID: String]) {
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating else { return }
            for window in manager.allWindows where !window.isClosing {
                window.agentModeViewModel.agentSessionLinkPublishCreatorNames(names)
            }
        }
    }

    func agentSessionLinkSheetWindow(windowID: Int) -> NSWindow? {
        windowSnapshot.withLockUnchecked { $0.sheetWindowsByWindowID[windowID]?.window }
    }

    func agentSessionLinkCandidate(
        for endpoint: DomainAgentSessionLinkEndpointIdentity, includeLocation: Bool
    ) -> AgentSessionLinkEndpointCandidate? {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled, includeLocation { AgentSessionLinkCatalogReadProbe.record(1) }
        #endif
        if let runtime = independentLinkRuntime(for: endpoint) {
            return runtime.agentSessionLinkOversightCandidate(for: endpoint, includeLocation: includeLocation)
        }
        #if DEBUG
            guard let window = uniqueRoutingWindow(withID: endpoint.windowID),
                  let workspace = window.activeWorkspace, workspace.id == endpoint.workspaceID,
                  let tab = workspace.composeTabs.first(where: { $0.id == endpoint.tabID }),
                  let host = debugRuntimeHost(
                      forWindowID: endpoint.windowID,
                      fallbackTab: tab,
                      fallbackWorkspaceID: workspace.id
                  ),
                  let runtime = host.scope.linkExecution,
                  let candidate = debugWindowCandidate(
                      in: window, tab: tab, workspace: workspace,
                      host: host, runtime: runtime, includeLocation: includeLocation
                  ),
                  candidate.domainEndpoint == endpoint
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
        for sessionID in sessionIDs {
            if let candidate = independentLinkCandidate(sessionID: sessionID, includeLocation: includeLocation) {
                result[sessionID, default: []].append(candidate)
            }
        }
        #if DEBUG
            let snapshot = routingInventory.snapshot
            let countsByWindowID = Dictionary(snapshot.windows.map { ($0.windowID, 1) }, uniquingKeysWith: +)
            for window in snapshot.windows where !window.isClosing && countsByWindowID[window.windowID] == 1 {
                guard let workspace = window.activeWorkspace else { continue }
                for tab in workspace.composeTabs {
                    guard let sessionID = tab.activeAgentSessionID, sessionIDs.contains(sessionID),
                          let host = debugRuntimeHost(
                              forWindowID: window.windowID,
                              fallbackTab: tab,
                              fallbackWorkspaceID: workspace.id
                          ),
                          let runtime = host.scope.linkExecution
                    else { continue }
                    if let candidate = debugWindowCandidate(
                        in: window, tab: tab, workspace: workspace,
                        host: host, runtime: runtime, includeLocation: includeLocation
                    ) {
                        result[sessionID, default: []].append(candidate)
                    }
                }
            }
        #endif
        return result
    }

    // MARK: - Observations, status projections, and subagent census

    func agentSessionLinkRunFacts(
        for candidate: AgentSessionLinkEndpointCandidate, capturedStatus: DomainAgentSessionLinkStatus
    ) -> AgentRunQuietFacts? {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint) {
            return runtime.agentSessionLinkRunFacts(for: candidate, capturedStatus: capturedStatus)
        }
        #if DEBUG
            guard !isTerminating, let runtime = debugLinkRuntime(forWindowID: candidate.windowID) else { return nil }
            return runtime.agentSessionLinkRunFacts(for: candidate, capturedStatus: capturedStatus)
        #else
            return nil
        #endif
    }

    func agentSessionLinkObservationSnapshot(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> DomainAgentSessionObservationSnapshot {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint),
           let command = runtime.admit(candidate)
        {
            let store = cachedLinkCensus(for: candidate.workspaceID)
            let census = store?.available == true ? store?.census : nil
            let counts = census?.counts(for: candidate.sessionID)
            return Self.observationSnapshot(
                for: command.writer.session, candidate: candidate,
                subagentCounts: counts.map { ($0.running, $0.finished) },
                children: census?.childrenByParent[candidate.sessionID] ?? []
            )
        }
        #if DEBUG
            if let runtime = debugLinkRuntime(forWindowID: candidate.windowID),
               let session = runtime.sessions[candidate.tabID],
               session.activeAgentSessionID == candidate.sessionID
            {
                let store = cachedLinkCensus(for: candidate.workspaceID)
                let census = store?.available == true ? store?.census : nil
                let counts = census?.counts(for: candidate.sessionID)
                return Self.observationSnapshot(
                    for: session, candidate: candidate,
                    subagentCounts: counts.map { ($0.running, $0.finished) },
                    children: census?.childrenByParent[candidate.sessionID] ?? []
                )
            }
        #endif
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: .idle,
            board: DomainAgentSessionLaneBoard(
                runOutcome: .none,
                failureReason: nil,
                sendBlockers: [AgentModeViewModel.SendBlocker.sessionUnavailable.rawValue],
                subagentRunning: 0,
                subagentFinished: 0
            ),
            idleForSend: false,
            pendingInteractionKind: nil,
            latestVisibleAssistantPreview: nil,
            visibleRowCount: 0,
            lastActivityAt: Date()
        )
    }

    private func cachedLinkCensus(for workspaceID: UUID) -> AgentSessionLinkCensusStore? {
        guard let box = linkCensusesByWorkspaceID[workspaceID] else { return nil }
        if let store = box.value { return store }
        linkCensusesByWorkspaceID.removeValue(forKey: workspaceID)
        return nil
    }

    func linkCensus(for activation: AgentSessionHostWorkspaceActivation, workspaceID: UUID) -> AgentSessionLinkCensusStore {
        if let existing = activation.linkCensus { return existing }
        let store = cachedLinkCensus(for: workspaceID) ?? AgentSessionLinkCensusStore(workspaceID: workspaceID, runtime: agentRuntimeStore)
        activation.linkCensus = store
        linkCensusesByWorkspaceID[workspaceID] = WeakCensusStore(store)
        store.prime(from: activation)
        return store
    }

    func agentSessionLinkRefreshSubagentCensus(
        for candidates: [AgentSessionLinkEndpointCandidate]
    ) async {
        #if DEBUG
            if AgentSessionLinkCatalogReadProbe.enabled { AgentSessionLinkCatalogReadProbe.record(3) }
        #endif
        guard !isTerminating else { return }
        // One metadata load per workspace/window in a multi-target poll or wait. Never activate a
        // workspace or switch focus just to observe it.
        var independent = Set<UUID>()
        var windowTargets: [(windowID: Int, workspaceID: UUID)] = []
        var seenWindowTargets: Set<String> = []
        for candidate in candidates {
            if let runtime = independentLinkRuntime(for: candidate.domainEndpoint),
               let activation = runtime.admit(candidate)?.writer.scope.executableHost?.workspaceActivation,
               activation.isCurrent
            {
                let store = linkCensus(for: activation, workspaceID: candidate.workspaceID)
                if independent.insert(candidate.workspaceID).inserted {
                    await store.refresh(from: activation)
                }
                continue
            }
            let key = "\(candidate.windowID):\(candidate.workspaceID.uuidString)"
            if seenWindowTargets.insert(key).inserted {
                windowTargets.append((candidate.windowID, candidate.workspaceID))
            }
        }
        guard !windowTargets.isEmpty else { return }
        await windowStatesManager?.refreshLocalWindowSubagentCensus(targets: windowTargets)
    }

    func agentSessionLinkForgetDeletedSubagent(_ sessionID: UUID) {
        guard !isTerminating else { return }
        forgetDeletedSubagentRuntimeOnly(sessionID)
        Task { @MainActor [weak windowStatesManager] in
            guard let manager = windowStatesManager, !manager.isTerminating else { return }
            for window in manager.allWindows where !window.isClosing {
                window.agentModeViewModel.agentSessionLinkForgetDeletedSubagent(sessionID)
            }
        }
    }

    func forgetDeletedSubagentRuntimeOnly(_ sessionID: UUID) {
        guard !isTerminating else { return }
        schedulePreparedOversightCleanup()
        linkCensusesByWorkspaceID = linkCensusesByWorkspaceID.filter { $0.value.value != nil }
        for box in linkCensusesByWorkspaceID.values {
            box.value?.rebuild()
        }
        _ = sessionID
    }

    func agentSessionLinkStatusProjection(
        for candidate: AgentSessionLinkEndpointCandidate
    ) -> AgentSessionLinkStatusProjection? {
        if let runtime = independentLinkRuntime(for: candidate.domainEndpoint), let command = runtime.admit(candidate) {
            return Self.statusProjection(for: command.writer.session)
        }
        #if DEBUG
            guard let runtime = debugLinkRuntime(forWindowID: candidate.windowID),
                  let session = runtime.sessions[candidate.tabID],
                  session.activeAgentSessionID == candidate.sessionID
            else { return nil }
            return Self.statusProjection(for: session)
        #else
            return nil
        #endif
    }

    // MARK: - Pure runtime status & observation projections

    static func statusProjection(for session: AgentTabSession) -> AgentSessionLinkStatusProjection {
        let pendingInteraction = pendingInteractionKind(for: session)
        return AgentSessionLinkStatusProjection(
            status: linkStatus(for: session, pendingInteraction: pendingInteraction),
            pendingInteractionKind: pendingInteraction,
            lastActivityAt: session.lastActivityAt
        )
    }

    static func observationSnapshot(
        for session: AgentTabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child] = []
    ) -> DomainAgentSessionObservationSnapshot {
        let projection = statusProjection(for: session)
        let blockers = sendBlockers(for: session, candidate: candidate, status: projection.status)
        return DomainAgentSessionObservationSnapshot(
            sessionID: candidate.sessionID,
            displayName: candidate.displayName,
            providerDisplayName: candidate.providerDisplayName,
            status: projection.status,
            board: laneBoard(
                for: session,
                blockers: blockers,
                subagentCounts: subagentCounts,
                children: children
            ),
            idleForSend: blockers.isEmpty,
            waitingOn: session.oversight.waitingOn,
            pendingInteractionKind: projection.pendingInteractionKind,
            pendingApprovalID: session.pendingApproval?.id,
            latestVisibleAssistantPreview: latestVisibleAssistantPreview(for: session),
            visibleRowCount: session.transcriptCanonicalVisibleRowCount,
            lastActivityAt: session.lastActivityAt,
            context: session.observationContextLoad
        )
    }

    private static func pendingInteractionKind(
        for session: AgentTabSession
    ) -> DomainAgentSessionLinkPendingInteractionKind? {
        if session.pendingApproval != nil { return .approval }
        if session.pendingPermissionsRequest != nil { return .permission }
        if session.pendingApplyEditsReview != nil || session.pendingWorktreeMergeReview != nil {
            return .review
        }
        if session.pendingAskUser != nil { return .question }
        if session.pendingUserInputRequest != nil || session.pendingMCPElicitationRequest != nil {
            return .input
        }
        return nil
    }

    private static func linkStatus(
        for session: AgentTabSession,
        pendingInteraction: DomainAgentSessionLinkPendingInteractionKind?
    ) -> DomainAgentSessionLinkStatus {
        if pendingInteraction != nil || session.waitingPrompt != nil { return .awaitingUser }
        switch session.runState {
        case .running:
            return .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval:
            return .awaitingUser
        case .idle, .completed, .cancelled, .failed:
            return .idle
        }
    }

    private static func sendBlockers(
        for session: AgentTabSession,
        candidate: AgentSessionLinkEndpointCandidate,
        status: DomainAgentSessionLinkStatus
    ) -> [AgentModeViewModel.SendBlocker] {
        var blockers: [AgentModeViewModel.SendBlocker] = []
        if status != .idle { blockers.append(.statusNotIdle) }
        if session.runState.isActive || AgentSessionLinkExecutionRuntime.providerSwitchHasOwnedCarryingAttempt(session) {
            blockers.append(.runStateActive)
        }
        if !session.hasLoadedPersistedState { blockers.append(.persistedStateNotLoaded) }
        if session.bindingTransitionInProgress { blockers.append(.bindingTransitionInProgress) }
        if session.terminalCommitInProgress { blockers.append(.terminalCommitInProgress) }
        if session.mcpFollowUpRunPending { blockers.append(.mcpFollowUpRunPending) }
        if session.isComposerSubmissionInFlight { blockers.append(.composerSubmissionInFlight) }
        if session.isPreparingInitialWorktree { blockers.append(.preparingInitialWorktree) }
        if session.isChangingExecutionLocation { blockers.append(.changingExecutionLocation) }
        if !session.pendingInstructions.isEmpty { blockers.append(.pendingInstructions) }
        if !session.pendingACPSteeringInstructions.isEmpty { blockers.append(.pendingACPSteeringInstructions) }
        if !session.pendingClaudeSteeringInstructions.isEmpty { blockers.append(.pendingClaudeSteeringInstructions) }
        if session.oversight.pendingAutoWake != nil { blockers.append(.pendingAutoWake) }
        if session.selfCompactState.blocksOverseerDelivery { blockers.append(.pendingSelfCompact) }
        if session.stopState.isStopping(binding: session.persistentSessionBindingIdentity) {
            blockers.append(.stopInProgress)
        }
        if session.isSettlingACPBackgroundCompaction { blockers.append(.backgroundCompactionSettling) }
        if candidate.isClosing { blockers.append(.candidateClosing) }
        if session.subscriptionAccountBinding.blocksProviderOperations {
            blockers.append(.targetSubscriptionReadOnly)
        }
        if AgentSessionLinkExecutionRuntime.providerSwitchUnconfirmed(session) {
            blockers.append(.providerSwitchUnconfirmed)
        }
        if AgentSessionLinkExecutionRuntime.providerSwitchNeedsReview(session) {
            blockers.append(.providerHandoverNeedsReview)
        }
        return blockers.sorted { $0.rawValue < $1.rawValue }
    }

    private static func laneBoard(
        for session: AgentTabSession,
        blockers: [AgentModeViewModel.SendBlocker],
        subagentCounts: (running: Int, finished: Int)?,
        children: [DomainAgentSessionLaneBoard.Child]
    ) -> DomainAgentSessionLaneBoard {
        let runOutcome: DomainAgentSessionLaneBoard.RunOutcome = switch session.runState {
        case .idle: .none
        case .running: .running
        case .waitingForUser, .waitingForQuestion, .waitingForApproval: .awaitingUser
        case .completed: .completed
        case .cancelled: .cancelled
        case .failed: .failed
        }
        let revision = session.lastTerminalCommitRevision
        let stampedReason = revision.flatMap { revision -> DomainAgentRunSnapshot.FailureReason? in
            guard revision.terminalState == session.runState else { return nil }
            return revision.failureReason
        }
        let failureReason: DomainAgentSessionLaneBoard.FailureReason? = switch session.runState {
        case .cancelled:
            .cancelled
        case .failed:
            stampedReason.flatMap { DomainAgentSessionLaneBoard.FailureReason(rawValue: $0.rawValue) }
        case .idle, .running, .waitingForUser, .waitingForQuestion, .waitingForApproval, .completed:
            nil
        }
        return DomainAgentSessionLaneBoard(
            runOutcome: runOutcome,
            failureReason: failureReason,
            sendBlockers: blockers.map(\.rawValue),
            subagentRunning: subagentCounts?.running ?? 0,
            subagentFinished: subagentCounts?.finished ?? 0,
            subagentCountsKnown: subagentCounts != nil,
            children: children
        )
    }

    private static func latestVisibleAssistantPreview(for session: AgentTabSession) -> String? {
        session.latestPeerAssistantText.flatMap { text in
            let redacted = AgentSessionLinkTextRedactor
                .redact(text.trimmingCharacters(in: .whitespacesAndNewlines), homeDirectory: NSHomeDirectory())
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return redacted.isEmpty ? nil : redacted
        }
    }
}
